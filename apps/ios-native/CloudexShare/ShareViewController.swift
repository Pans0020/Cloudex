import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let statusLabel = UILabel()
    private let doneButton = UIButton(type: .system)
    private let progress = UIActivityIndicatorView(style: .medium)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        statusLabel.text = String(localized: "正在添加到 Cloudex…")
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        doneButton.setTitle(String(localized: "完成"), for: .normal)
        doneButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        doneButton.titleLabel?.adjustsFontForContentSizeCategory = true
        let buttonHeight = doneButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        buttonHeight.priority = .defaultHigh
        buttonHeight.isActive = true
        doneButton.addTarget(self, action: #selector(finish), for: .touchUpInside)
        doneButton.isHidden = true
        progress.startAnimating()
        let stack = UIStackView(arrangedSubviews: [progress, statusLabel, doneButton])
        stack.axis = .vertical
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        ])
        Task { await saveSharedContent() }
    }

    private func saveSharedContent() async {
        guard let inboxURL = CloudexShared.inboxURL else {
            showResult(String(localized: "共享容器不可用，请检查 Cloudex 签名配置"))
            return
        }
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        var texts: [String] = []
        func appendText(_ raw: String?) {
            guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  text.prefix(5).lowercased() != "file:", !texts.contains(text) else { return }
            texts.append(text)
        }
        var imageData: Data?
        for item in items {
            appendText(item.attributedContentText?.string)
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    guard imageData == nil else {
                        showResult(String(localized: "每次只能分享一张图片。"))
                        return
                    }
                    guard let jpeg = await loadPhoto(provider) else {
                        showResult(String(localized: "无法读取图片，本次分享未保存。"))
                        return
                    }
                    guard jpeg.count <= CloudexPhoto.maximumBytes else {
                        showResult(String(localized: "图片超过 10 MB"))
                        return
                    }
                    imageData = jpeg
                }
                // A file URL also conforms to public.url. It is never the user's caption.
                if let value = await loadText(provider, type: .url) {
                    if let url = URL(string: value), url.scheme != nil, !url.isFileURL { appendText(value) }
                } else if !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    appendText(await loadText(provider, type: .plainText))
                }
            }
        }
        guard !texts.isEmpty || imageData != nil else {
            showResult(String(localized: "没有可分享的图片、网址或文字"))
            return
        }
        let id = UUID().uuidString
        let imageName = imageData.map { _ in "\(id).jpg" }
        let item = SharedItem(id: id, text: texts.joined(separator: "\n"),
                              imageName: imageName, createdAt: Date())
        do {
            try await Task.detached(priority: .userInitiated) { [imageData] in
                let metadata = try JSONEncoder().encode(item)
                let file = imageName.map { inboxURL.appendingPathComponent($0) }
                try FileManager.default.createDirectory(at: inboxURL, withIntermediateDirectories: true)
                if let imageData, let file { try imageData.write(to: file, options: .atomic) }
                do {
                    try metadata.write(to: inboxURL.appendingPathComponent("\(id).json"), options: .atomic)
                } catch {
                    if let file { try? FileManager.default.removeItem(at: file) }
                    throw error
                }
            }.value
            showResult(String(localized: "已添加，打开 Cloudex 选择主机和会话"))
        } catch {
            showResult(String(format: NSLocalizedString("保存失败：%@", comment: ""), error.localizedDescription))
        }
    }

    private func loadPhoto(_ provider: NSItemProvider) async -> Data? {
        let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        let result: (fileProvided: Bool, jpeg: Data?) = await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { file, _ in
                // NSItemProvider removes its temporary file as soon as this callback returns.
                continuation.resume(returning: (file != nil, file.flatMap { CloudexPhoto.jpeg(from: $0) }))
            }
        }
        if result.fileProvided { return result.jpeg }
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                continuation.resume(returning: data.flatMap { CloudexPhoto.jpeg(from: $0) })
            }
        }
    }

    private func loadText(_ provider: NSItemProvider, type: UTType) async -> String? {
        guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            if type == .url {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    continuation.resume(returning: url?.absoluteString)
                }
            } else {
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    continuation.resume(returning: text)
                }
            }
        }
    }

    private func showResult(_ message: String) {
        progress.stopAnimating()
        statusLabel.text = message
        doneButton.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    @objc private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

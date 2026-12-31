import Foundation
import CryptoKit
import Combine
import gitdiff
import QuickLook
import SwiftUI
import WebKit

struct WorkspaceFilesView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let rootPath: String
    let onSelect: ((RemoteFileEntry) -> Void)?

    @State private var currentPath: String
    @State private var history: [String] = []
    @State private var entries: [RemoteFileEntry] = []
    @State private var isLoading = false
    @State private var loadGeneration = 0
    @State private var previewItem: FilePreviewRequest?
    @State private var errorText: String?

    init(rootPath: String, onSelect: ((RemoteFileEntry) -> Void)? = nil) {
        self.rootPath = rootPath
        self.onSelect = onSelect
        _currentPath = State(initialValue: rootPath)
    }

    var body: some View {
        Group {
            if rootPath.isEmpty {
                ContentUnavailableView("没有工作区", systemImage: "folder.badge.questionmark", description: Text("请先选择一个项目或打开带工作目录的对话。"))
            } else {
                WorkspaceFileList(entries: entries, isLoading: isLoading, errorText: errorText,
                                  picksAttachment: onSelect != nil, open: open, reload: load)
                    .safeAreaInset(edge: .bottom, spacing: 0) { workspacePathBar }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CloudexTheme.homeCanvas)
        .task(id: currentPath) { await load() }
        .sheet(item: $previewItem) { item in
            FilePreviewSheet(request: item)
        }
    }

    private var workspacePathBar: some View {
        WorkspacePathBar(
            rootPath: rootPath,
            currentPath: currentPath,
            canGoBack: !history.isEmpty,
            isLoading: isLoading && !entries.isEmpty,
            onBack: {
                if let previous = history.popLast() { currentPath = previous }
            },
            onSelectPath: jump(to:)
        )
    }

    private func jump(to path: String) {
        guard path != currentPath else { return }
        history.append(currentPath)
        currentPath = path
    }

    private func open(_ entry: RemoteFileEntry) {
        if entry.isDirectory {
            history.append(currentPath)
            currentPath = entry.path
            return
        }
        if let onSelect { onSelect(entry) }
        else { previewItem = FilePreviewRequest(path: entry.path, client: viewModel.client, root: rootPath) }
    }

    private func load() async {
        guard !currentPath.isEmpty else { return }
        loadGeneration += 1
        let generation = loadGeneration
        defer { if loadGeneration == generation { isLoading = false } }
        let requestedPath = currentPath
        let scope = viewModel.client.cacheScope
        isLoading = true
        errorText = nil
        do {
            let result = try await viewModel.listFiles(path: requestedPath)
            guard !Task.isCancelled, generation == loadGeneration, currentPath == requestedPath,
                  viewModel.client.cacheScope == scope else { return }
            currentPath = result.path
            entries = result.entries
        } catch {
            guard !Task.isCancelled, generation == loadGeneration, currentPath == requestedPath,
                  viewModel.client.cacheScope == scope else { return }
            entries = []
            errorText = error.localizedDescription
        }
    }
}

/// The workspace and the attachment picker present the same remote directory.
private struct WorkspaceFileList: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let entries: [RemoteFileEntry]
    let isLoading: Bool
    let errorText: String?
    let picksAttachment: Bool
    let open: (RemoteFileEntry) -> Void
    let reload: () async -> Void

    var body: some View {
        Group {
            if entries.isEmpty && isLoading {
                ProgressView {
                    if picksAttachment { Text("读取电脑文件…") } else { Text("读取工作区…") }
                }
            } else if let errorText, entries.isEmpty {
                ContentUnavailableView {
                    Label("无法读取目录", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorText)
                } actions: {
                    Button("重新读取") { Task { await reload() } }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
            } else {
                List(entries) { entry in
                    Button { open(entry) } label: {
                        fileLabel(entry)
                    }
                    .buttonStyle(CloudexPressStyle())
                    .disabled(isLoading)
                    .listRowInsets(EdgeInsets(top: 6, leading: CloudexTheme.inset,
                                              bottom: 6, trailing: CloudexTheme.inset))
                    .listRowBackground(CloudexTheme.surface)
                }
                .listStyle(.insetGrouped)
                .contentMargins(.top, 8, for: .scrollContent)
                .scrollContentBackground(.hidden)
                .refreshable { await reload() }
                .overlay {
                    if entries.isEmpty {
                        ContentUnavailableView {
                            Label(cloudexLocalized("%lld 个文件", Int64(0)), systemImage: "folder")
                        }
                        .allowsHitTesting(false)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tint(CloudexTheme.accent)
    }

    private func fileLabel(_ entry: RemoteFileEntry) -> some View {
        let color = entry.isDirectory ? CloudexTheme.accent : CloudexTheme.secondary
        return HStack(spacing: 12) {
            Image(systemName: iconName(for: entry))
                .font(.body)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(color)
                .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
                .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(!entry.isDirectory)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                if !entry.isDirectory, let size = entry.size, let bytes = Int64(exactly: size) {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(CloudexTheme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if entry.isDirectory {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CloudexTheme.secondary)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: picksAttachment ? "paperclip" : "eye")
                    .font(.subheadline)
                    .foregroundStyle(CloudexTheme.accent)
                    .accessibilityLabel(cloudexLocalized(picksAttachment ? "添加附件" : "预览"))
            }
        }
        .frame(minHeight: CloudexTheme.actionSize)
        .contentShape(Rectangle())
    }

    private func iconName(for entry: RemoteFileEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        switch (entry.name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "heic", "heif": return "photo"
        case "pdf": return "doc.richtext"
        case "swift", "js", "ts", "json", "html", "css", "py", "sh": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

private struct ProjectReviewDisplayItem: Identifiable {
    let id: String
    let line: ProjectReviewLine?
    let hiddenLineRange: ClosedRange<Int>?
}

// Keep one offset per page, not one String per line of a potentially large file.
private struct ReviewSource: Sendable {
    static let pageSize = 48
    let path: String
    private let text: String
    private let starts: [String.Index]
    private let count: Int

    enum Failure: LocalizedError {
        case unreadable, changed
        var errorDescription: String? {
            cloudexLocalized(self == .changed ? "文件已变化，请刷新审阅后重试。" : "无法读取隐藏行内容")
        }
    }

    init(data: Data, file: ProjectReviewFile) throws {
        if let expected = file.newContentSHA256 {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == expected else { throw Failure.changed }
        }
        guard let source = CodePreviewFile.decode(data) else { throw Failure.unreadable }
        let text = source.replacingOccurrences(of: "\r\n", with: "\n")
        let bytes = text.utf8
        var start = bytes.startIndex
        var offsets = [String.Index]()
        var number = 0
        // The diff and the working file are separate reads. Verify the new-side lines we know.
        var expected = file.lines.lazy.filter { $0.kind != "deletion" }.makeIterator()
        var next = expected.next()
        while start < bytes.endIndex {
            if number.isMultiple(of: Self.pageSize) { offsets.append(start) }
            let end = bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
            number += 1
            if let line = next, line.lineNumber == number {
                let value = line.text.dropLast(line.text.hasSuffix("\r") ? 1 : 0)
                guard bytes[start..<end].elementsEqual(value.utf8) else { throw Failure.changed }
                next = expected.next()
            }
            if end == bytes.endIndex { break }
            start = bytes.index(after: end)
        }
        guard next == nil, file.newLineCount == nil || file.newLineCount == number else { throw Failure.changed }
        self.path = file.path
        self.text = text
        self.starts = offsets
        self.count = number
    }

    func lines(_ range: ClosedRange<Int>) throws -> [ProjectReviewLine] {
        guard range.lowerBound > 0, range.upperBound <= count else { throw Failure.changed }
        let firstPage = (range.lowerBound - 1) / Self.pageSize
        let endPage = (range.upperBound - 1) / Self.pageSize + 1
        let end = endPage < starts.count ? starts[endPage] : text.endIndex
        let lines = text.utf8[starts[firstPage]..<end].split(separator: 10, omittingEmptySubsequences: false)
        return range.map { number in
            let line = lines[number - firstPage * Self.pageSize - 1]
            return ProjectReviewLine(kind: "context", text: String(decoding: line, as: UTF8.self), lineNumber: number)
        }
    }
}

struct ProjectReviewView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rootPath: String

    @State private var review: ProjectReviewResponse?
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var collapsedFileIDs = Set<String>()
    @State private var cachedSource: ReviewSource?
    @State private var hiddenLineContents: [String: [ProjectReviewLine]] = [:]
    @State private var loadingHiddenSegmentIDs = Set<String>()
    @State private var reviewLoadGeneration = 0

    var body: some View {
        Group {
            if rootPath.isEmpty {
                ContentUnavailableView("没有工作区", systemImage: "folder.badge.questionmark", description: Text("请先选择一个项目或打开带工作目录的对话。"))
            } else if isLoading && review == nil {
                ProgressView("读取改动…")
            } else if let review, review.displayableFiles.isEmpty {
                ContentUnavailableView {
                    Label("没有可显示的文本改动", systemImage: "checkmark.circle")
                } description: {
                    Text("二进制文件不会显示，当前没有可展开的文本差异。")
                } actions: {
                    reloadButton
                }
            } else if review == nil {
                ContentUnavailableView {
                    if errorText != nil {
                        Label("无法读取审阅内容", systemImage: "exclamationmark.triangle")
                    } else {
                        Label("审阅暂时不可用", systemImage: "arrow.clockwise.circle")
                    }
                } description: {
                    if let errorText { Text(errorText) }
                    else { Text("请下拉刷新，或检查服务器连接。") }
                } actions: {
                    reloadButton
                }
            } else {
                reviewContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CloudexTheme.homeCanvas)
        .tint(CloudexTheme.accent)
        .task(id: rootPath) { await load() }
        .refreshable { await load() }
        .alert("无法读取审阅内容", isPresented: Binding(
            get: { errorText != nil && review != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("刷新") { Task { await load() } }
            Button("好", role: .cancel) {}
        } message: {
            Text(errorText ?? cloudexLocalized("未知错误"))
        }
    }

    private var reloadButton: some View {
        Button("重新读取") { Task { await load() } }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isLoading)
    }

    @ViewBuilder
    private var reviewContent: some View {
        if let review {
            let files = review.displayableFiles
            let totalAdditions = files.reduce(0) { $0 + $1.additions }
            let totalDeletions = files.reduce(0) { $0 + $1.deletions }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    let base = Label(cloudexLocalized("相对 %@", review.base), systemImage: "arrow.triangle.branch")
                        .font(.subheadline.weight(.semibold))
                    let count = Text(cloudexLocalized("%lld 个文件", Int64(files.count)))
                        .font(.footnote)
                    let changes = changeCounts(totalAdditions, totalDeletions)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            base
                            Spacer(minLength: 0)
                            count
                            changes
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            base
                            ViewThatFits(in: .horizontal) {
                                HStack {
                                    count
                                    Spacer()
                                    changes
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    count
                                    changes
                                }
                            }
                        }
                    }
                    .foregroundStyle(CloudexTheme.secondary)
                    .accessibilityElement(children: .combine)

                    ForEach(Array(files.enumerated()), id: \.offset) { index, file in
                        reviewFile(file, identity: "\(index)-\(file.path)")
                    }
                }
                .padding(.horizontal, CloudexTheme.edge)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func changeCounts(_ additions: Int, _ deletions: Int) -> some View {
        HStack(spacing: 8) {
            Text("+\(additions)").foregroundStyle(CloudexTheme.accent)
            Text("-\(deletions)").foregroundStyle(CloudexTheme.failure)
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .layoutPriority(1)
    }

    private func reviewFile(_ file: ProjectReviewFile, identity: String) -> some View {
        let isCollapsed = collapsedFileIDs.contains(identity)

        return VStack(alignment: .leading, spacing: 0) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 8))
            HStack(spacing: 4) {
                layout {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: statusIcon(file.status))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(statusColor(file.status))
                            .accessibilityLabel(statusTitle(file.status))
                        Text(file.path)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    changeCounts(file.additions, file.deletions)
                }
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        if isCollapsed {
                            collapsedFileIDs.remove(identity)
                        } else {
                            collapsedFileIDs.insert(identity)
                        }
                    }
                } label: {
                    Image(systemName: isCollapsed ? "chevron.forward" : "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(CloudexTheme.accent)
                        .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CloudexPressStyle())
                .accessibilityLabel(cloudexLocalized(isCollapsed ? "展开文件差异" : "收起文件差异"))
                .accessibilityValue(file.path)
            }
            .padding(.leading, CloudexTheme.inset)
            .padding(.trailing, 4)
            .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 12 : 4)

            if !isCollapsed {
                if file.lines.isEmpty {
                    Text(statusTitle(file.status))
                        .font(.caption)
                        .foregroundStyle(CloudexTheme.secondary)
                        .padding(.horizontal, CloudexTheme.inset)
                        .padding(.bottom, 12)
                } else {
                    ForEach(displayItems(for: file, identity: identity)) { item in
                        if let line = item.line {
                            CodexDiffLineRow(line: makeDiffLine(line))
                        } else if let range = item.hiddenLineRange {
                            hiddenSegment(item.id, file: file, range: range)
                        }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .cloudexSurface(radius: 16)
    }

    private func displayItems(for file: ProjectReviewFile, identity: String) -> [ProjectReviewDisplayItem] {
        let lines = file.lines
        guard !lines.isEmpty else { return [] }
        let changedIndexes = lines.indices.filter { index in
            lines[index].kind == "addition" || lines[index].kind == "deletion"
        }
        var ranges: [ClosedRange<Int>] = []
        for index in changedIndexes {
            let proposed = max(lines.startIndex, index - 1)...min(lines.index(before: lines.endIndex), index + 1)
            if let last = ranges.last, proposed.lowerBound <= last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, proposed.upperBound)
            } else {
                ranges.append(proposed)
            }
        }

        if ranges.isEmpty {
            let lastIndex = min(lines.count - 1, 1)
            var items = (0...lastIndex).map { index in
                ProjectReviewDisplayItem(
                    id: "\(identity)-line-\(index)",
                    line: lines[index],
                    hiddenLineRange: nil
                )
            }
            if let hiddenRange = hiddenLineRange(after: lines[lastIndex], in: file) {
                items.append(ProjectReviewDisplayItem(
                    id: "\(identity)-hidden-0",
                    line: nil,
                    hiddenLineRange: hiddenRange
                ))
            }
            return items
        }

        var items: [ProjectReviewDisplayItem] = []
        var hiddenIndex = 0
        var lastVisibleLine: ProjectReviewLine?

        for range in ranges {
            let firstLine = lines[range.lowerBound]
            let hiddenRange: ClosedRange<Int>?
            if let lastVisibleLine {
                let start = diffLineNumber(lastVisibleLine) + 1
                let end = diffLineNumber(firstLine) - 1
                hiddenRange = start <= end ? start...end : nil
            } else {
                let end = diffLineNumber(firstLine) - 1
                hiddenRange = end > 0 ? 1...end : nil
            }
            if let hiddenRange {
                items.append(ProjectReviewDisplayItem(
                    id: "\(identity)-hidden-\(hiddenIndex)",
                    line: nil,
                    hiddenLineRange: hiddenRange
                ))
                hiddenIndex += 1
            }

            for index in range {
                items.append(ProjectReviewDisplayItem(
                    id: "\(identity)-line-\(index)",
                    line: lines[index],
                    hiddenLineRange: nil
                ))
            }
            lastVisibleLine = lines[range.upperBound]
        }

        if let lastVisibleLine {
            if let hiddenRange = hiddenLineRange(after: lastVisibleLine, in: file) {
                items.append(ProjectReviewDisplayItem(
                    id: "\(identity)-hidden-\(hiddenIndex)",
                    line: nil,
                    hiddenLineRange: hiddenRange
                ))
            }
        }
        return items
    }

    private func diffLineNumber(_ line: ProjectReviewLine) -> Int {
        max(line.lineNumber, 1)
    }

    private func hiddenLineRange(after line: ProjectReviewLine, in file: ProjectReviewFile) -> ClosedRange<Int>? {
        let lineNumber = diffLineNumber(line)
        let totalLineCount = line.kind == "deletion"
            ? (file.oldLineCount ?? lineNumber)
            : (file.newLineCount ?? lineNumber)
        let start = lineNumber + 1
        guard start <= totalLineCount else { return nil }
        return start...totalLineCount
    }

    @ViewBuilder
    private func hiddenSegment(_ id: String, file: ProjectReviewFile, range: ClosedRange<Int>) -> some View {
        let lines = hiddenLineContents[id] ?? []
        let remaining = range.count - lines.count
        let amount = min(ReviewSource.pageSize, remaining)
        let loading = loadingHiddenSegmentIDs.contains(id)
        let leading = range.lowerBound == 1
        let partial = amount < remaining
        let title = loading ? cloudexLocalized("正在读取 %lld 行", Int64(amount))
            : partial ? cloudexLocalized("展开 %lld 行（共隐藏 %lld 行）", Int64(amount), Int64(remaining))
            : cloudexLocalized("%lld 行隐藏，点击展开", Int64(amount))
        let more = Button {
            guard amount > 0, (hiddenLineContents[id]?.count ?? 0) == lines.count else { return }
            let first = leading ? range.upperBound - lines.count - (amount - 1) : range.lowerBound + lines.count
            expandHiddenSegment(id, file: file, range: first...(first + (amount - 1)), prepend: leading)
        } label: {
            HStack(spacing: 8) {
                if loading { ProgressView().controlSize(.small) }
                else { Image(systemName: "arrow.up.and.down") }
                Text(title)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(CloudexTheme.accent)
            .padding(.horizontal, CloudexTheme.inset)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: CloudexTheme.actionSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(CloudexPressStyle())
        .disabled(isLoading || loading)
        .background(CloudexTheme.selectedFill)
        .accessibilityLabel(loading || partial ? title : cloudexLocalized("展开隐藏的 %lld 行", Int64(amount)))

        if leading && remaining > 0 { more }
        ForEach(lines, id: \.lineNumber) { line in
            CodexDiffLineRow(line: makeDiffLine(line))
        }
        if !leading && remaining > 0 { more }
    }

    private func expandHiddenSegment(_ id: String, file: ProjectReviewFile, range: ClosedRange<Int>, prepend: Bool) {
        guard !isLoading, loadingHiddenSegmentIDs.insert(id).inserted else { return }
        let generation = reviewLoadGeneration
        let scope = viewModel.client.cacheScope
        Task { @MainActor in
            defer { if generation == reviewLoadGeneration { loadingHiddenSegmentIDs.remove(id) } }
            do {
                guard generation == reviewLoadGeneration, scope == viewModel.client.cacheScope else { return }
                let source: ReviewSource
                if let cachedSource, cachedSource.path == file.path {
                    source = cachedSource
                } else {
                    let filePath = (rootPath as NSString).appendingPathComponent(file.path)
                    let data = try await viewModel.previewFile(path: filePath)
                    guard generation == reviewLoadGeneration, scope == viewModel.client.cacheScope else { return }
                    source = try await Task.detached(priority: .userInitiated) {
                        try ReviewSource(data: data, file: file)
                    }.value
                }
                let page = try await Task.detached(priority: .userInitiated) { try source.lines(range) }.value
                guard generation == reviewLoadGeneration, scope == viewModel.client.cacheScope, !Task.isCancelled else { return }
                cachedSource = source
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    if prepend { hiddenLineContents[id, default: []].insert(contentsOf: page, at: 0) }
                    else { hiddenLineContents[id, default: []].append(contentsOf: page) }
                }
            } catch {
                if generation == reviewLoadGeneration, scope == viewModel.client.cacheScope,
                   !Task.isCancelled, !isCancellationError(error) {
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func makeDiffLine(_ line: ProjectReviewLine) -> DiffLine {
        switch line.kind {
        case "addition":
            return DiffLine(type: .added, content: line.text, oldLineNumber: nil, newLineNumber: line.lineNumber)
        case "deletion":
            return DiffLine(type: .removed, content: line.text, oldLineNumber: line.lineNumber, newLineNumber: nil)
        default:
            return DiffLine(type: .context, content: line.text, oldLineNumber: line.lineNumber, newLineNumber: line.lineNumber)
        }
    }

    private func statusTitle(_ status: String) -> String {
        switch status {
        case "added": return cloudexLocalized("新增文件")
        case "deleted": return cloudexLocalized("文件已删除")
        case "renamed": return cloudexLocalized("文件已重命名")
        default: return cloudexLocalized("文件已修改")
        }
    }

    private func statusIcon(_ status: String) -> String {
        switch status {
        case "added": return "plus"
        case "deleted": return "minus"
        case "renamed": return "arrow.right"
        default: return "pencil"
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "added": return CloudexTheme.accent
        case "deleted": return CloudexTheme.failure
        case "renamed": return CloudexTheme.attention
        default: return CloudexTheme.secondary
        }
    }

    private func load() async {
        guard !rootPath.isEmpty else { return }
        reviewLoadGeneration += 1
        let generation = reviewLoadGeneration
        defer { if generation == reviewLoadGeneration { isLoading = false } }
        isLoading = true
        errorText = nil
        loadingHiddenSegmentIDs.removeAll()
        do {
            let result = try await viewModel.loadProjectReview(path: rootPath)
            guard generation == reviewLoadGeneration, !Task.isCancelled else { return }
            cachedSource = nil
            hiddenLineContents.removeAll()
            review = result
        } catch {
            guard generation == reviewLoadGeneration, !Task.isCancelled, !isCancellationError(error) else { return }
            errorText = error.localizedDescription
        }
    }

    private func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return (error as NSError).code == NSURLErrorCancelled
    }
}

struct WorkspacePathBar: View {
    let rootPath: String
    let currentPath: String
    let canGoBack: Bool
    let isLoading: Bool
    let onBack: () -> Void
    let onSelectPath: (String) -> Void

    @State private var overflows = false
    @State private var scrollGeneration = 0
    @ScaledMetric(relativeTo: .subheadline) private var labelHeight: CGFloat = 26

    var body: some View {
        let items = pathItems
        let height = max(CloudexTheme.actionSize, labelHeight + 8)
        HStack(spacing: 0) {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(canGoBack ? CloudexTheme.accent : CloudexTheme.secondary)
                    .frame(width: height, height: height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CloudexPressStyle())
            .accessibilityLabel("返回")
            .accessibilityIdentifier("workspace-folder-back")
            .disabled(!canGoBack)

            Divider()
                .frame(height: 20)

            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(Array(items.enumerated()), id: \.element.path) { index, item in
                                let isCurrent = index == items.count - 1
                                if index > 0 {
                                    Image(systemName: "chevron.forward")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(CloudexTheme.secondary)
                                        .accessibilityHidden(true)
                                }

                                if isCurrent {
                                    HStack(spacing: 8) {
                                        if isLoading {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "folder.fill")
                                                .foregroundStyle(CloudexTheme.accent)
                                        }
                                        Text(item.name).fontWeight(.semibold)
                                    }
                                    .padding(.horizontal, 8)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(cloudexLocalized("当前文件夹，%@", item.name))
                                    .accessibilityValue(isLoading ? cloudexLocalized("正在加载") : "")
                                    .accessibilityAddTraits(.isSelected)
                                } else {
                                    Button { onSelectPath(item.path) } label: {
                                        Text(item.name)
                                            .foregroundStyle(CloudexTheme.accent)
                                            .padding(.horizontal, 8)
                                            .frame(minWidth: CloudexTheme.actionSize, minHeight: height)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(CloudexPressStyle())
                                    .accessibilityLabel(cloudexLocalized("返回文件夹，%@", item.name))
                                }
                            }
                        }
                        .font(.subheadline)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(height: geometry.size.height, alignment: .center)
                        .overlay(alignment: .trailing) {
                            Color.clear
                                .frame(width: 1, height: 1)
                                .id("workspace-path-trailing-anchor")
                        }
                        .background {
                            GeometryReader { contentGeometry in
                                Color.clear.preference(
                                    key: WorkspacePathContentWidthKey.self,
                                    value: contentGeometry.size.width
                                )
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .frame(height: geometry.size.height, alignment: .center)
                    .onPreferenceChange(WorkspacePathContentWidthKey.self) { contentWidth in
                        let overflowing = contentWidth > geometry.size.width + 1
                        if overflows != overflowing { overflows = overflowing }
                        guard overflowing else { return }
                        scrollToCurrent(using: proxy)
                    }
                    .onChange(of: currentPath) { _, _ in
                        guard overflows else { return }
                        scrollToCurrent(using: proxy)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(height: height)
        .liquidGlass(in: Capsule())
        .padding(.horizontal, CloudexTheme.edge)
        .padding(.vertical, 8)
    }

    private var pathItems: [WorkspacePathItem] {
        let root = WorkspacePathDescriptor(rootPath)
        let current = WorkspacePathDescriptor(currentPath)
        let rootName = root.lastComponent ?? cloudexLocalized("工作区")
        var items = [WorkspacePathItem(name: rootName, path: rootPath)]

        guard current.isDescendant(of: root) else {
            return [WorkspacePathItem(
                name: current.lastComponent ?? cloudexLocalized("工作区"),
                path: currentPath
            )]
        }

        var accumulatedPath = rootPath
        for component in current.components.dropFirst(root.components.count) {
            accumulatedPath = root.appending(component: component, to: accumulatedPath)
            items.append(WorkspacePathItem(name: String(component), path: accumulatedPath))
        }
        return items
    }

    private func scrollToCurrent(using proxy: ScrollViewProxy) {
        scrollGeneration += 1
        let generation = scrollGeneration

        for delay in [0.0, 0.06, 0.18] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard overflows, scrollGeneration == generation else { return }
                proxy.scrollTo("workspace-path-trailing-anchor", anchor: .trailing)
            }
        }
    }
}

private struct WorkspacePathContentWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct WorkspacePathItem {
    let name: String
    let path: String
}

/// Describes a remote path without relying on the host platform's path rules.
/// The app runs on iOS, but the server may be running on Windows.
private struct WorkspacePathDescriptor {
    let anchor: String
    let components: [Substring]
    let separator: Character
    let isWindows: Bool

    init(_ path: String) {
        let slashPath = path.replacingOccurrences(of: "\\", with: "/")
        let hasDrivePrefix = slashPath.count >= 2
            && slashPath[slashPath.index(slashPath.startIndex, offsetBy: 1)] == ":"
        isWindows = path.contains("\\") || hasDrivePrefix
        separator = path.contains("\\") ? "\\" : "/"

        if hasDrivePrefix {
            anchor = String(slashPath.prefix(3))
            let start = slashPath.index(slashPath.startIndex, offsetBy: min(3, slashPath.count))
            components = slashPath[start...].split(separator: "/", omittingEmptySubsequences: true)
        } else if slashPath.hasPrefix("/") {
            anchor = "/"
            components = slashPath.drop(while: { $0 == "/" })
                .split(separator: "/", omittingEmptySubsequences: true)
        } else {
            anchor = ""
            components = slashPath.split(separator: "/", omittingEmptySubsequences: true)
        }
    }

    var lastComponent: String? {
        components.last.map(String.init)
    }

    func isDescendant(of parent: WorkspacePathDescriptor) -> Bool {
        guard comparison(anchor) == comparison(parent.anchor),
              components.count > parent.components.count else {
            return false
        }

        return zip(parent.components, components).allSatisfy {
            comparison(String($0)) == comparison(String($1))
        }
    }

    func appending(component: Substring, to path: String) -> String {
        let component = String(component)
        if path.hasSuffix("/") || path.hasSuffix("\\") {
            return path + component
        }
        return path + String(separator) + component
    }

    private func comparison(_ value: String) -> String {
        isWindows ? value.lowercased() : value
    }
}

struct WorkspaceBrowserView: View {
    @StateObject private var model = WorkspaceBrowserModel()
    @State private var address = "https://www.google.com"
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { model.goBack() } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoBack)
                .accessibilityLabel("返回")

                if model.canGoForward {
                    Button { model.goForward() } label: {
                        Image(systemName: "chevron.right")
                            .frame(width: 36, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("前进")
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }

                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("输入网址", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($addressFocused)
                        .onSubmit { openAddress() }
                    if model.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Button { openAddress() } label: {
                            Image(systemName: "arrow.right.circle.fill")
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Button { model.reload() } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新")
            }
            .font(.body.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .animation(.easeInOut(duration: 0.18), value: model.canGoForward)

            WorkspaceWebView(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .onAppear {
            if model.currentURL == nil { model.load(address) }
        }
        .onReceive(model.$currentURL.compactMap { $0 }) { url in
            guard !addressFocused else { return }
            address = url.absoluteString
        }
    }

    private func openAddress() {
        addressFocused = false
        model.load(address)
    }
}

@MainActor
private final class WorkspaceBrowserModel: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var currentURL: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func load(_ value: String) {
        var normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        if URLComponents(string: normalized)?.scheme == nil { normalized = "https://" + normalized }
        guard let url = URL(string: normalized) else { return }
        webView.load(URLRequest(url: url))
    }

    func goBack() { if webView.canGoBack { webView.goBack() } }
    func goForward() { if webView.canGoForward { webView.goForward() } }
    func reload() { webView.reload() }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { update(from: webView) }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { update(from: webView) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { update(from: webView) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { update(from: webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { update(from: webView) }

    private func update(from webView: WKWebView) {
        currentURL = webView.url
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
    }
}

private struct WorkspaceWebView: UIViewRepresentable {
    @ObservedObject var model: WorkspaceBrowserModel

    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
}

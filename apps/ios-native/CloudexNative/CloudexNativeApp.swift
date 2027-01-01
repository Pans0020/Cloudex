import SwiftUI
import UserNotifications

extension Notification.Name {
    static let cloudexOpenNotificationSettings = Notification.Name("CloudexOpenNotificationSettings")
}

@main
struct CloudexNativeApp: App {
    @UIApplicationDelegateAdaptor(CloudexAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = CloudexAppDelegate.applicationModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            CloudexRootView(viewModel: viewModel)
                .tint(CloudexTheme.accent)
                #if DEBUG
                .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("--ui-dark-fixture") ? .dark : nil)
                #endif
                .environmentObject(viewModel)
                .onOpenURL { url in
                    if let target = viewModel.widgetLinks.destination(for: url) {
                        CloudexAppDelegate.notifications.navigate(to: target)
                    }
                }
                .onAppear {
                    CloudexAppDelegate.notifications.setAppIsInForeground(scenePhase == .active)
                }
                .onChange(of: scenePhase) { _, phase in
                    CloudexAppDelegate.notifications.setAppIsInForeground(phase == .active)
                    if phase == .active {
                        Task { await viewModel.resumeFromForeground() }
                    } else if phase == .background {
                        viewModel.suspendForBackground()
                        for approval in viewModel.pendingApprovals where viewModel.approvalFailures[approval.id] == nil {
                            CloudexAppDelegate.notifications.scheduleApproval(approval, profileID: viewModel.selectedServerProfileID)
                        }
                    }
                }
        }
    }
}

final class CloudexAppDelegate: NSObject, UIApplicationDelegate {
    // An authenticated action can launch the app before a scene appears.
    static let applicationModel = AppViewModel()
    static let notifications = CloudexNotificationManager()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.notifications.attach(viewModel: Self.applicationModel)
        Self.notifications.configure()
        return true
    }
}

final class CloudexNotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let approvalCategory = "CLOUDEX_APPROVAL"
    static let allowAction = "CLOUDEX_APPROVAL_ALLOW"
    static let sessionAction = "CLOUDEX_APPROVAL_SESSION"
    static let denyAction = "CLOUDEX_APPROVAL_DENY"

    private weak var viewModel: AppViewModel?
    private var appIsInForeground = false
    private var pendingRoute: ConversationRoute?

    func configure() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--ui-") }) { return }
        #endif
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.approvalCategory,
                actions: [
                    UNNotificationAction(identifier: Self.allowAction, title: cloudexLocalized("允许"), options: [.authenticationRequired]),
                    UNNotificationAction(identifier: Self.sessionAction, title: cloudexLocalized("本会话允许"), options: [.authenticationRequired]),
                    UNNotificationAction(identifier: Self.denyAction, title: cloudexLocalized("拒绝本次"), options: [.destructive, .authenticationRequired])
                ],
                intentIdentifiers: [],
                options: [.customDismissAction]
            )
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge, .providesAppNotificationSettings]) { _, _ in }
    }

    @MainActor func attach(viewModel: AppViewModel) {
        self.viewModel = viewModel
        openPendingRoute()
    }

    @MainActor func setAppIsInForeground(_ value: Bool) {
        appIsInForeground = value
        if value { openPendingRoute() }
    }

    @MainActor func navigate(to target: TaskDestination) {
        pendingRoute = .task(target)
        openPendingRoute()
    }

    @MainActor private func openPendingRoute() {
        guard appIsInForeground, let viewModel, let route = pendingRoute else { return }
        pendingRoute = nil
        Task { await viewModel.openFromSystem(route) }
    }

    func scheduleApproval(_ approval: ApprovalRequest, profileID: String?) {
        guard UserDefaults.standard.object(forKey: "cloudex.notifyApprovals") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = cloudexLocalized("Cloudex 需要你的确认")
        content.body = approval.notificationSummary
        content.sound = .default
        if let requestKey = approval.requestKey {
            if approval.allowsQuickResponse { content.categoryIdentifier = Self.approvalCategory }
            content.userInfo = ["approvalID": approval.id, "requestKey": requestKey]
            if let profileID { content.userInfo["profileID"] = profileID }
        }
        let request = UNNotificationRequest(
            identifier: "approval-\(approval.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    func removeApproval(_ approvalID: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["approval-\(approvalID)"])
        center.removeDeliveredNotifications(withIdentifiers: ["approval-\(approvalID)"])
    }

    func scheduleTaskResult(destination: TaskDestination, title: String, success: Bool, detail: String? = nil) {
        let enabled = UserDefaults.standard.object(
            forKey: success ? "cloudex.notifyTaskSuccess" : "cloudex.notifyTaskFailure"
        ) as? Bool ?? true
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = cloudexLocalized(success ? "任务已完成" : "任务失败")
        content.body = detail?.isEmpty == false ? "\(title)\n\(detail!)" : title
        content.sound = .default
        guard let data = try? JSONEncoder().encode(destination) else { return }
        content.userInfo = ["taskDestination": data]
        let request = UNNotificationRequest(
            identifier: "task-result-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        openSettingsFor notification: UNNotification?
    ) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .cloudexOpenNotificationSettings, object: nil)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let data = content.userInfo["taskDestination"] as? Data,
           let target = try? JSONDecoder().decode(TaskDestination.self, from: data) {
            Task { @MainActor [weak self] in
                self?.navigate(to: target)
                completionHandler()
            }
            return
        }
        guard let approvalID = content.userInfo["approvalID"] as? String,
              let requestKey = content.userInfo["requestKey"] as? String else {
            completionHandler()
            return
        }
        let profileID = content.userInfo["profileID"] as? String
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            Task { @MainActor [weak self] in
                self?.pendingRoute = .review(id: approvalID, key: requestKey, profileID: profileID)
                self?.openPendingRoute()
                completionHandler()
            }
            return
        }
        let decision: ApprovalDecision?
        switch response.actionIdentifier {
        case Self.allowAction: decision = .accept
        case Self.sessionAction: decision = .acceptForSession
        case Self.denyAction: decision = .decline
        default: decision = nil
        }
        guard let decision, response.notification.request.content.categoryIdentifier == Self.approvalCategory else {
            completionHandler()
            return
        }
        Task { @MainActor [weak self] in
            await self?.viewModel?.handleApprovalDecision(id: approvalID, key: requestKey, profileID: profileID, decision: decision)
            completionHandler()
        }
    }
}

private extension ApprovalRequest {
    var notificationSummary: String {
        if !allowsQuickResponse { return cloudexLocalized("请在 Cloudex 中查看完整请求") }
        if let command, !command.isEmpty { return cloudexLocalized("命令：%@", command) }
        if let reason, !reason.isEmpty { return reason }
        return cloudexLocalized("有一项操作等待确认")
    }
}

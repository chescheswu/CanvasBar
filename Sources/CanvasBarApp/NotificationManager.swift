import AppKit
import Foundation
import UserNotifications
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 原生系统通知管理

@MainActor
public final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationManager()

    private var didSetup = false
    private var didNotifyAuthExpiredThisCycle = false

    private var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    public func setup() {
        guard isAppBundle, !didSetup else { return }
        didSetup = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
    }

    private func ensureAuthorized() async -> Bool {
        guard isAppBundle else { return false }
        setup()
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    public func resetAuthExpiredThrottle() {
        didNotifyAuthExpiredThisCycle = false
    }

    public func notifyNewFiles(totalCount: Int, courseSummaries: [(String, Int)]) {
        guard totalCount > 0, Cfg.notifyNewFiles, isAppBundle else { return }
        Task { @MainActor in
            guard await ensureAuthorized() else { return }
            let content = UNMutableNotificationContent()
            content.title = "CanvasBar 同步了 \(totalCount) 个新课件"
            let parts = courseSummaries.prefix(4).map { "\($0.0) (\($0.1))" }
            content.body = parts.joined(separator: "、") + (courseSummaries.count > 4 ? " 等" : "")
            content.sound = .default
            content.userInfo = ["action": "openSyncRoot"]
            let req = UNNotificationRequest(
                identifier: "new-files-\(Int(Date().timeIntervalSince1970))",
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(req)
        }
    }

    public func checkDdlReminders() {
        guard Cfg.notifyDdl, isAppBundle else { return }
        let st = AppState.shared
        let now = Date()
        var newlyNotified = false

        for e in st.upcomingSoon {
            guard let due = e.dueDate else { continue }
            let remaining = due.timeIntervalSince(now)
            guard remaining > 0 else { continue }

            let threshold: String?
            let leadText: String
            if remaining <= 3 * 3600 {
                threshold = "3h"
                let mins = max(1, Int(remaining / 60))
                leadText = mins >= 60 ? "约 \(mins / 60) 小时后截止" : "\(mins) 分钟后截止"
            } else if remaining <= 24 * 3600 {
                threshold = "24h"
                let hrs = max(1, Int(remaining / 3600))
                leadText = "还有 \(hrs) 小时截止"
            } else {
                threshold = nil
                leadText = ""
            }

            guard let th = threshold else { continue }
            let key = "\(e.id)|\(th)"
            guard !st.notifiedDdlKeys.contains(key) else { continue }
            st.notifiedDdlKeys.insert(key)
            newlyNotified = true

            let courseName = st.courses.first { String($0.id) == e.context }?.name ?? "Canvas"
            let title = "DDL 提醒 · \(leadText)"
            let body = "\(courseName)：\(e.title)（\(e.dueText)）"
            let targetURL = e.url ?? ""

            Task { @MainActor in
                guard await ensureAuthorized() else { return }
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                content.userInfo = ["action": "openURL", "url": targetURL]
                let req = UNNotificationRequest(identifier: "ddl-\(key)", content: content, trigger: nil)
                try? await UNUserNotificationCenter.current().add(req)
            }
        }

        if newlyNotified {
            st.saveState()
        }
    }

    public func notifyAuthExpiredIfNeeded() {
        guard Cfg.notifyAuthExpired, isAppBundle, !didNotifyAuthExpiredThisCycle else { return }
        didNotifyAuthExpiredThisCycle = true
        Task { @MainActor in
            guard await ensureAuthorized() else { return }
            let content = UNMutableNotificationContent()
            content.title = "Canvas 登录会话已过期"
            content.body = "静默重登未能完成，点击菜单栏 CanvasBar 重新登录。"
            content.sound = .default
            content.userInfo = ["action": "login"]
            let req = UNNotificationRequest(identifier: "auth-expired", content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(req)
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let action = info["action"] as? String ?? ""
        let urlStr = info["url"] as? String ?? ""
        Task { @MainActor in
            switch action {
            case "openSyncRoot":
                NSWorkspace.shared.open(syncRoot)
            case "openURL":
                if let u = URL(string: urlStr), !urlStr.isEmpty {
                    NSWorkspace.shared.open(u)
                } else {
                    NSWorkspace.shared.open(URL(string: Cfg.origin)!)
                }
            case "login":
                AuthManager.shared.showLogin()
            default:
                break
            }
        }
        completionHandler()
    }
}

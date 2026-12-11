import AppKit
import Foundation
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - App 入口（纯 AppKit）

@main
public enum CanvasBarMain {
    public static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        SingleInstance.enforce()

        MenuController.shared.install()
        URLCache.shared = URLCache(memoryCapacity: 16 << 20, diskCapacity: 200 << 20)
        trimLogIfNeeded()

        if let u = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let ic = NSImage(contentsOf: u) {
            NSApp.applicationIconImage = ic
        }

        Cfg.load()
        AutoStart.syncPathIfEnabled()
        AppState.shared.autoStartOn = AutoStart.isEnabled
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: syncRoot, withIntermediateDirectories: true)

        log("CanvasBar v\(Updater.currentVersion) 启动 | canvas=\(Cfg.origin) | 同步周期=\(Cfg.syncIntervalMinutes)m | Token模式=\(Cfg.useApiToken) | 自动分类=\(Cfg.autoCategorize) | macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        SingleVersion.enforce(currentVersion: Updater.currentVersion)
        AppState.shared.reloadManifest()
        let mi = AppState.shared.manifest
        log("菜单文件索引: \(mi.count) 门课 / \(mi.values.reduce(0) { $0 + $1.count }) 个文件")

        NotificationManager.shared.setup()
        Scheduler.shared.start()

        Task { @MainActor in
            let st = AppState.shared
            st.consumeAddDdlHook()
            await st.refreshLibrary(force: true)

            if !Cfg.useApiToken {
                await AuthManager.shared.migrateCookiesFromWebKitIfNeeded()
            }

            var loggedIn = await CanvasClient.shared.verifySelf()
            if !loggedIn && !Cfg.useApiToken && CookieVault.hasStoredCookies() {
                loggedIn = await AuthManager.shared.silentRelogin()
            }

            if loggedIn {
                st.authState = Cfg.useApiToken ? .tokenMode : .connected
                let interval = TimeInterval(Cfg.syncIntervalMinutes * 60)
                let due = st.lastSync.map { Date().timeIntervalSince($0) > interval } ?? true
                let forced = consumeSyncRequest()
                if due || forced {
                    await SyncEngine.shared.syncAll()
                }
            } else {
                st.authState = .expired
                if st.lastSync == nil && !Cfg.useApiToken {
                    st.progress = "首次使用：请登录 Canvas"
                    AuthManager.shared.showLogin()
                } else {
                    NotificationManager.shared.notifyAuthExpiredIfNeeded()
                }
            }

            NotificationManager.shared.checkDdlReminders()
            await Updater.checkSilentlyIfDue()
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        Scheduler.shared.stop()
        flushLog()
    }
}

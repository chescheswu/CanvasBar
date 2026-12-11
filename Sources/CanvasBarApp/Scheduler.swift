import AppKit
import Foundation
import Network
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 事件驱动调度器（周期心跳 + 跨零点刷新 + 唤醒/断网重连恢复）

@MainActor
public final class Scheduler {
    public static let shared = Scheduler()

    private var periodicTimer: Timer?
    private var midnightTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var wasOffline = false
    private var pendingResumeTask: Task<Void, Never>?

    private init() {}

    public func start() {
        stop()

        // 1) 30 分钟常规周期（心跳 + 钩子 + 到期同步 + DDL 提醒 + 每日更新检查）
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { _ in
            Task { @MainActor in
                await Scheduler.shared.runPeriodicTick()
            }
        }

        // 2) 跨零点精准刷新菜单栏 DDL 剩余天数与通知
        scheduleMidnightTimer()

        // 3) 系统休眠唤醒监听
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                Scheduler.shared.scheduleResumeCheck(reason: "系统唤醒")
            }
        }

        // 4) 网络路径恢复监听
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in
                let me = Scheduler.shared
                if !satisfied {
                    me.wasOffline = true
                } else if me.wasOffline {
                    me.wasOffline = false
                    me.scheduleResumeCheck(reason: "网络恢复")
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "local.chester.canvasbar.netmon"))
        pathMonitor = monitor
    }

    public func stop() {
        periodicTimer?.invalidate()
        periodicTimer = nil
        midnightTimer?.invalidate()
        midnightTimer = nil
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        pendingResumeTask?.cancel()
        pendingResumeTask = nil
    }

    private func scheduleMidnightTimer() {
        midnightTimer?.invalidate()
        let cal = Calendar.current
        let now = Date()
        guard let nextMidnight = cal.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 5), matchingPolicy: .nextTime) else {
            return
        }
        let interval = max(5, nextMidnight.timeIntervalSince(now))
        midnightTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
            Task { @MainActor in
                MenuController.shared.updateLabel()
                NotificationManager.shared.checkDdlReminders()
                Scheduler.shared.scheduleMidnightTimer()
            }
        }
    }

    private func scheduleResumeCheck(reason: String) {
        pendingResumeTask?.cancel()
        pendingResumeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            log("调度器: \(reason)，执行会话保活与到期检查")
            await runPeriodicTick()
        }
    }

    public func runPeriodicTick() async {
        let state = AppState.shared
        MenuController.shared.updateLabel()
        state.consumeAddDdlHook()
        NotificationManager.shared.checkDdlReminders()
        await Updater.checkSilentlyIfDue()

        let libStale = state.libLastRefresh.map { Date().timeIntervalSince($0) > 2 * 3600 } ?? true
        if libStale {
            await state.refreshLibrary()
        }

        guard !state.isSyncing else { return }
        await SyncEngine.shared.keepAlive()

        let interval = TimeInterval(Cfg.syncIntervalMinutes * 60)
        let due = state.lastSync.map { Date().timeIntervalSince($0) > interval } ?? true
        let forced = consumeSyncRequest()
        guard due || forced else { return }
        await SyncEngine.shared.syncAll()
    }
}

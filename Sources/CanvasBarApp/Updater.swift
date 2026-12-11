import AppKit
import Foundation
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 检查更新 / 一键更新（GitHub Releases）

public enum Updater {
    public static let repo = "chescheswu/CanvasBar"
    @MainActor public static var isBusy = false

    public static var currentVersion: String {
        if let v = ProcessInfo.processInfo.environment["CANVASBAR_VERSION_OVERRIDE"],
           !v.trimmingCharacters(in: .whitespaces).isEmpty { return v }
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
    }

    public struct Release: Decodable {
        public let tag_name: String
        public let name: String?
        public let html_url: String
        public let published_at: String?
        public let assets: [Asset]
        public struct Asset: Decodable {
            public let name: String
            public let browser_download_url: String
        }
    }

    public enum UpdateError: LocalizedError {
        case message(String)
        public var errorDescription: String? {
            if case let .message(m) = self { return m }
            return nil
        }
    }

    public static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 60
        return URLSession(configuration: c)
    }()

    @MainActor
    public static func showAlert(_ a: NSAlert) -> NSApplication.ModalResponse {
        showTopAlert(a)
    }

    public static func fetchLatest() async throws -> Release {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw UpdateError.message("无效的 API 地址")
        }
        var req = URLRequest(url: url)
        req.setValue("CanvasBar-Updater", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else {
            throw UpdateError.message("GitHub 返回 HTTP \(code)")
        }
        return try JSONDecoder().decode(Release.self, from: data)
    }

    /// 每日后台静默检查一次（不弹窗，有新版只打角标）
    @MainActor
    public static func checkSilentlyIfDue() async {
        guard Cfg.autoCheckUpdates, !isBusy else { return }
        let st = AppState.shared
        if let last = st.lastUpdateCheck, Date().timeIntervalSince(last) < 24 * 3600 {
            return
        }
        st.lastUpdateCheck = Date()
        do {
            let rel = try await fetchLatest()
            let clean = rel.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: " vV"))
            if VersionCompare.isNewer(rel.tag_name, than: currentVersion) {
                st.availableUpdateVersion = clean
                log("静默检查更新：发现新版本 \(rel.tag_name)")
            } else {
                st.availableUpdateVersion = nil
            }
            st.saveState()
        } catch {
            st.saveState()
        }
    }

    @MainActor
    public static func checkFromMenu() {
        guard !isBusy else { return }
        isBusy = true
        let state = AppState.shared
        state.progress = "正在检查更新…"
        log("检查更新：用户触发（当前 v\(currentVersion)）")
        Task { @MainActor in
            do {
                let rel = try await fetchLatest()
                state.progress = ""
                state.lastUpdateCheck = Date()
                if VersionCompare.isNewer(rel.tag_name, than: currentVersion) {
                    state.availableUpdateVersion = rel.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: " vV"))
                    state.saveState()
                    log("检查更新：远端 \(rel.tag_name) → 有新版本，弹窗提示")
                    promptUpdate(rel)
                } else {
                    state.availableUpdateVersion = nil
                    state.saveState()
                    isBusy = false
                    log("检查更新：远端 \(rel.tag_name) → 已是最新")
                    let a = NSAlert()
                    a.messageText = "已是最新版本（v\(currentVersion)）"
                    var info = "GitHub 最新 Release：\(rel.tag_name)"
                    if let d = rel.published_at { info += "（\(d.prefix(10)) 发布）" }
                    a.informativeText = info
                    a.addButton(withTitle: "好")
                    _ = showAlert(a)
                }
            } catch {
                isBusy = false
                state.progress = ""
                log("检查更新失败: \(error.localizedDescription)")
                let a = NSAlert()
                a.messageText = "检查更新失败"
                a.informativeText = "\(error.localizedDescription)\n可稍后重试，或直接打开 GitHub 发布页查看。"
                a.addButton(withTitle: "好")
                a.addButton(withTitle: "打开发布页")
                if showAlert(a) == .alertSecondButtonReturn,
                   let u = URL(string: "https://github.com/\(repo)/releases") {
                    NSWorkspace.shared.open(u)
                }
            }
        }
    }

    @MainActor
    public static func promptUpdate(_ rel: Release) {
        let a = NSAlert()
        a.messageText = "发现新版本 \(rel.tag_name)（当前 v\(currentVersion)）"
        var info = ""
        if let d = rel.published_at { info += "发布于 \(d.prefix(10))\n" }
        if let n = rel.name, !n.isEmpty { info += "\(n)\n" }
        info += "\n「一键更新」将自动下载、校验、替换并重启，无需其它操作。"
        a.informativeText = info
        a.addButton(withTitle: "一键更新")
        a.addButton(withTitle: "查看 Release 页面")
        a.addButton(withTitle: "稍后")
        let r = showAlert(a)
        if r == .alertFirstButtonReturn {
            performUpdate(rel)
        } else if r == .alertSecondButtonReturn {
            isBusy = false
            if let u = URL(string: rel.html_url) { NSWorkspace.shared.open(u) }
        } else {
            isBusy = false
        }
    }

    @MainActor
    public static func performUpdate(_ rel: Release) {
        if AppState.shared.isSyncing {
            isBusy = false
            let a = NSAlert()
            a.messageText = "当前正在同步课程"
            a.informativeText = "请等待本轮同步完成后再执行一键更新，以免中断下载。"
            a.addButton(withTitle: "好")
            _ = showAlert(a)
            return
        }
        isBusy = true
        let state = AppState.shared
        let targetApp = Bundle.main.bundlePath
        let parentDir = (targetApp as NSString).deletingLastPathComponent
        log("一键更新：开始（target=\(targetApp)）")
        guard FileManager.default.isWritableFile(atPath: parentDir) else {
            isBusy = false
            fallbackToReleasePage(rel, why: "当前 App 所在目录不可写（\(parentDir)），无法自动更新。")
            return
        }
        guard let asset = rel.assets.first(where: { $0.name.hasSuffix("universal.zip") })
                ?? rel.assets.first(where: { $0.name.hasSuffix(".zip") }) else {
            isBusy = false
            fallbackToReleasePage(rel, why: "该 Release 未附带 zip 安装包。")
            return
        }
        state.progress = "正在下载 \(asset.name) …"
        Task { @MainActor in
            do {
                let zip = try await download(asset)
                state.progress = "下载完成，正在解压与校验…"
                let staged = try stage(zip: zip, expectVersion: rel.tag_name)
                state.progress = "更新包就绪，正在重启替换…"
                try applyAndRelaunch(stagedApp: staged, targetApp: targetApp, zip: zip)
            } catch {
                isBusy = false
                state.progress = ""
                log("更新失败: \(error.localizedDescription)")
                let a = NSAlert()
                a.messageText = "更新失败"
                a.informativeText = "\(error.localizedDescription)\n已保留当前版本，可稍后重试。"
                a.addButton(withTitle: "好")
                _ = showAlert(a)
            }
        }
    }

    @MainActor
    public static func fallbackToReleasePage(_ rel: Release, why: String) {
        let a = NSAlert()
        a.messageText = "无法自动更新"
        a.informativeText = "\(why)\n已为你打开 Release 页面，可手动下载安装。"
        a.addButton(withTitle: "好")
        _ = showAlert(a)
        if let u = URL(string: rel.html_url) { NSWorkspace.shared.open(u) }
    }

    public static func download(_ asset: Release.Asset) async throws -> URL {
        guard let url = URL(string: asset.browser_download_url) else {
            throw UpdateError.message("无效的下载地址")
        }
        var req = URLRequest(url: url)
        req.setValue("CanvasBar-Updater", forHTTPHeaderField: "User-Agent")
        let (tmp, resp) = try await session.download(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw UpdateError.message("下载失败（HTTP \(code)）") }
        let dir = supportDir.appendingPathComponent("update", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent(asset.name)
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.moveItem(at: tmp, to: dst)
        return dst
    }

    public static func stage(zip: URL, expectVersion: String) throws -> URL {
        let dir = supportDir.appendingPathComponent("update/stage", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path]) == 0 else {
            throw UpdateError.message("解压失败（安装包可能不完整）")
        }
        guard let app = firstApp(in: dir) else {
            throw UpdateError.message("安装包内未找到 CanvasBar.app")
        }
        let v = (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? ""
        let expect = expectVersion.trimmingCharacters(in: CharacterSet(charactersIn: " vV"))
        guard !v.isEmpty, v == expect else {
            throw UpdateError.message("版本校验失败（包内 v\(v) ≠ 期望 v\(expect)）")
        }
        guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0 else {
            throw UpdateError.message("签名校验未通过（安装包可能被篡改）")
        }
        _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
        return app
    }

    private static func firstApp(in dir: URL) -> URL? {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return nil }
        for case let u as URL in en where u.pathExtension == "app" {
            return u
        }
        return nil
    }

    @discardableResult
    private static func run(_ bin: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    @MainActor
    public static func applyAndRelaunch(stagedApp: URL, targetApp: String, zip: URL) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let udir = supportDir.appendingPathComponent("update", isDirectory: true)
        let script = udir.appendingPathComponent("apply_update.sh")
        let oldBackup = udir.appendingPathComponent("CanvasBar-old.app").path
        let logPath = udir.appendingPathComponent("apply.log").path
        let stageDir = udir.appendingPathComponent("stage", isDirectory: true).path

        let qLog = shQuote(logPath)
        let qOld = shQuote(oldBackup)
        let qTarget = shQuote(targetApp)
        let qStaged = shQuote(stagedApp.path)
        let qStageDir = shQuote(stageDir)
        let qZip = shQuote(zip.path)

        let sh = """
        #!/bin/zsh
        exec >> \(qLog) 2>&1
        echo "[update] $(date '+%F %T') 等待旧实例退出（pid \(pid)）…"
        for i in {1..200}; do /bin/kill -0 \(pid) 2>/dev/null || break; sleep 0.3; done
        sleep 0.5
        if [ -d \(qOld) ]; then /usr/bin/trash \(qOld) >/dev/null 2>&1 || true; fi
        if /bin/mv \(qTarget) \(qOld); then
            if /usr/bin/ditto \(qStaged) \(qTarget); then
                /usr/bin/xattr -dr com.apple.quarantine \(qTarget) >/dev/null 2>&1 || true
                echo "[update] 替换完成，重启：\(targetApp)"
                /usr/bin/open \(qTarget)
                /usr/bin/trash \(qOld) >/dev/null 2>&1 || true
                /usr/bin/trash \(qStageDir) >/dev/null 2>&1 || true
                /usr/bin/trash \(qZip) >/dev/null 2>&1 || true
            else
                echo "[update] ditto 失败，回滚旧版本"
                /bin/mv \(qOld) \(qTarget)
                /usr/bin/open \(qTarget)
            fi
        else
            echo "[update] 无法移动旧 App（\(targetApp)）"
        fi
        """
        try sh.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [script.path]
        try p.run()
        log("更新：替换脚本已启动，应用即将退出以便替换")
        flushLog()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { NSApp.terminate(nil) }
    }
}

import AppKit
import Foundation
import ServiceManagement

// MARK: - 常量

/// 唯一写入边界：插件所有下载统一落在 ~/Documents/Canvas 同步/，不碰用户其他目录
public let syncRoot: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Documents/Canvas 同步", isDirectory: true)

public let supportDir: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("CanvasBar", isDirectory: true)

public let logURL: URL = supportDir.appendingPathComponent("log.txt")

public let bigFileLimitMB: Int = 300
public let smallImageLimitBytes: Int64 = 500 * 1024

public let videoExts: Set<String> = [
    "mp4", "m4v", "mov", "mkv", "avi", "wmv", "webm",
    "mpg", "mpeg", "3gp", "ts", "flv", "rmvb", "rm",
]

public let imageExts: Set<String> = [
    "png", "jpg", "jpeg", "gif", "svg", "webp", "ico", "bmp",
]

public let defaultPolyUOverrides: [Int64: String] = [
    6306: "Artificial Intelligence Concepts",
    3689: "Computer Programming in L&C",
    3691: "Digital Studies of Chinese Culture",
    3690: "Intro to Generative AI",
    4452: "Machine Learning & Data Analytics",
    3688: "The Ethical Context of GenAI",
    3445: "Understanding China and HK SAR",
    5470: "IT Security Training",
    3415: "Academic Integrity Tutorial",
]

// MARK: - 运行时配置（config.json）

public enum Cfg {
    public static let defaultOrigin = "https://canvas.polyu.edu.hk"
    public static let defaultSyncIntervalMinutes = 120
    public static let syncIntervalPresets: [(minutes: Int, label: String)] = [
        (30, "每 30 分钟"),
        (120, "每 2 小时（默认）"),
        (360, "每 6 小时"),
        (1200, "每天一次（20 小时）"),
    ]

    private static let lock = NSLock()
    private static var _origin = defaultOrigin
    private static var _host: String = URL(string: defaultOrigin)?.host ?? ""
    private static var _syncIntervalMinutes = defaultSyncIntervalMinutes
    private static var _displayOverrides: [Int64: String] = [:]
    private static var _useApiToken = false
    private static var _autoCategorize = true
    private static var _filterFilesSmallImages = true
    private static var _notifyNewFiles = true
    private static var _notifyDdl = true
    private static var _notifyAuthExpired = true
    private static var _autoCheckUpdates = true

    public static var origin: String { lock.lock(); defer { lock.unlock() }; return _origin }
    public static var host: String { lock.lock(); defer { lock.unlock() }; return _host }
    public static var syncIntervalMinutes: Int { lock.lock(); defer { lock.unlock() }; return _syncIntervalMinutes }
    public static var useApiToken: Bool { lock.lock(); defer { lock.unlock() }; return _useApiToken }
    public static var autoCategorize: Bool { lock.lock(); defer { lock.unlock() }; return _autoCategorize }
    public static var filterFilesSmallImages: Bool { lock.lock(); defer { lock.unlock() }; return _filterFilesSmallImages }
    public static var notifyNewFiles: Bool { lock.lock(); defer { lock.unlock() }; return _notifyNewFiles }
    public static var notifyDdl: Bool { lock.lock(); defer { lock.unlock() }; return _notifyDdl }
    public static var notifyAuthExpired: Bool { lock.lock(); defer { lock.unlock() }; return _notifyAuthExpired }
    public static var autoCheckUpdates: Bool { lock.lock(); defer { lock.unlock() }; return _autoCheckUpdates }

    public static var customDisplayOverrides: [Int64: String] {
        lock.lock(); defer { lock.unlock() }; return _displayOverrides
    }

    public static var configURL: URL { supportDir.appendingPathComponent("config.json") }

    public static func load(from url: URL? = nil) {
        let target = url ?? configURL
        guard let data = try? Data(contentsOf: target),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let o = obj["canvasOrigin"] as? String { apply(o) }
        if let mins = (obj["syncIntervalMinutes"] as? NSNumber)?.intValue {
            let clamped = max(15, mins)
            lock.lock(); _syncIntervalMinutes = clamped; lock.unlock()
        }
        if let rawOverrides = obj["displayOverrides"] as? [String: String] {
            var parsed: [Int64: String] = [:]
            for (k, v) in rawOverrides {
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if let cid = Int64(k), !trimmed.isEmpty {
                    parsed[cid] = trimmed
                }
            }
            lock.lock(); _displayOverrides = parsed; lock.unlock()
        }
        lock.lock()
        if let v = obj["useApiToken"] as? Bool { _useApiToken = v }
        if let v = obj["autoCategorize"] as? Bool { _autoCategorize = v }
        if let v = obj["filterFilesSmallImages"] as? Bool { _filterFilesSmallImages = v }
        if let v = obj["notifyNewFiles"] as? Bool { _notifyNewFiles = v }
        if let v = obj["notifyDdl"] as? Bool { _notifyDdl = v }
        if let v = obj["notifyAuthExpired"] as? Bool { _notifyAuthExpired = v }
        if let v = obj["autoCheckUpdates"] as? Bool { _autoCheckUpdates = v }
        lock.unlock()
    }

    public static func apply(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let h = URL(string: s)?.host, !h.isEmpty else { return }
        lock.lock()
        _origin = s
        _host = h
        lock.unlock()
    }

    public static func save(to url: URL? = nil) {
        let target = url ?? configURL
        lock.lock()
        let curOrigin = _origin
        let curInterval = _syncIntervalMinutes
        let curOverrides = _displayOverrides
        let curToken = _useApiToken
        let curCat = _autoCategorize
        let curFilterImg = _filterFilesSmallImages
        let curNotifyFiles = _notifyNewFiles
        let curNotifyDdl = _notifyDdl
        let curNotifyAuth = _notifyAuthExpired
        let curAutoCheck = _autoCheckUpdates
        lock.unlock()

        var obj: [String: Any] = [
            "canvasOrigin": curOrigin,
            "syncIntervalMinutes": curInterval,
            "useApiToken": curToken,
            "autoCategorize": curCat,
            "filterFilesSmallImages": curFilterImg,
            "notifyNewFiles": curNotifyFiles,
            "notifyDdl": curNotifyDdl,
            "notifyAuthExpired": curNotifyAuth,
            "autoCheckUpdates": curAutoCheck,
        ]
        if !curOverrides.isEmpty {
            obj["displayOverrides"] = Dictionary(uniqueKeysWithValues: curOverrides.map { (String($0.key), $0.value) })
        }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: target, options: .atomic)
        }
    }

    public static func save(origin raw: String) {
        apply(raw)
        save()
    }

    public static func save(syncIntervalMinutes mins: Int) {
        let clamped = max(15, mins)
        lock.lock(); _syncIntervalMinutes = clamped; lock.unlock()
        save()
    }

    public static func setUseApiToken(_ v: Bool) {
        lock.lock(); _useApiToken = v; lock.unlock(); save()
    }

    public static func setAutoCategorize(_ v: Bool) {
        lock.lock(); _autoCategorize = v; lock.unlock(); save()
    }

    public static func setFilterFilesSmallImages(_ v: Bool) {
        lock.lock(); _filterFilesSmallImages = v; lock.unlock(); save()
    }

    public static func setNotifyNewFiles(_ v: Bool) {
        lock.lock(); _notifyNewFiles = v; lock.unlock(); save()
    }

    public static func setNotifyDdl(_ v: Bool) {
        lock.lock(); _notifyDdl = v; lock.unlock(); save()
    }

    public static func setNotifyAuthExpired(_ v: Bool) {
        lock.lock(); _notifyAuthExpired = v; lock.unlock(); save()
    }

    public static func setAutoCheckUpdates(_ v: Bool) {
        lock.lock(); _autoCheckUpdates = v; lock.unlock(); save()
    }

    public static func setDisplayOverride(courseId: Int64, name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lock.lock()
        if trimmed.isEmpty {
            _displayOverrides.removeValue(forKey: courseId)
        } else {
            _displayOverrides[courseId] = trimmed
        }
        lock.unlock()
        save()
    }

    public static func displayOverride(for courseId: Int64) -> String? {
        lock.lock()
        let custom = _displayOverrides[courseId]
        let curOrigin = _origin
        lock.unlock()
        if let custom { return custom }
        if curOrigin == defaultOrigin { return defaultPolyUOverrides[courseId] }
        return nil
    }

    /// 提取可注册父域名（用于跨子域 SSO/会话 cookie 持久化，如 canvas.polyu.edu.hk -> polyu.edu.hk）
    public static func cookieRootDomain() -> String {
        let h = host.lowercased()
        let parts = h.split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return h }
        let suffix2 = parts.suffix(2).joined(separator: ".")
        let threePartSuffixes: Set<String> = ["edu.hk", "ac.uk", "edu.cn", "edu.au", "co.uk", "edu.tw", "edu.sg"]
        if parts.count >= 3 && threePartSuffixes.contains(suffix2) {
            return parts.suffix(3).joined(separator: ".")
        }
        return suffix2
    }
}

// MARK: - 异步日志

private let logQueue = DispatchQueue(label: "local.chester.canvasbar.log")
private let logDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss"
    return f
}()

public func log(_ s: String) {
    let ts = Date()
    logQueue.async {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let line = "[\(logDateFormatter.string(from: ts))] \(s)\n"
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8) ?? Data())
            try? h.close()
        } else {
            try? line.data(using: .utf8)?.write(to: logURL)
        }
    }
}

public func flushLog() {
    logQueue.sync {}
}

/// 日志裁剪：超过 512KB 时只保留尾部 128KB（防无限增长）
public func trimLogIfNeeded() {
    logQueue.async {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? NSNumber, size.intValue > 512 * 1024,
              let data = try? Data(contentsOf: logURL) else { return }
        let tailTarget = 128 * 1024
        guard data.count > tailTarget else { return }
        let cut = data.suffix(tailTarget)
        if let nl = cut.firstIndex(of: 0x0A) {
            let trimmed = cut.suffix(from: cut.index(after: nl))
            try? trimmed.write(to: logURL)
        }
    }
}

// MARK: - UI / 日期 / 命名工具

/// 弹窗并强制置顶（LSUIElement / 无 Dock 模式下确保可见与键盘焦点）
@MainActor
@discardableResult
public func showTopAlert(_ a: NSAlert) -> NSApplication.ModalResponse {
    a.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    a.window.level = .modalPanel
    NSApp.activate(ignoringOtherApps: true)
    a.window.orderFrontRegardless()
    a.window.makeKeyAndOrderFront(nil)
    return a.runModal()
}

/// 线程安全共享日期格式化器
public enum DateFmt {
    private static let lock = NSLock()
    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let mmddHHmm: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    private static let mmdd: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()

    public static func parseISO(_ s: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return isoFrac.date(from: s) ?? isoPlain.date(from: s)
    }

    public static func formatISO(_ d: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return isoPlain.string(from: d)
    }

    public static func formatFullDue(_ d: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return mmddHHmm.string(from: d)
    }

    public static func formatShortDue(_ d: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return mmdd.string(from: d)
    }

    /// 宽松解析：ISO8601 或 "yyyy-MM-dd HH:mm" / "yyyy-MM-dd"（本地时区）
    public static func parseLooseISO(_ s: String) -> String? {
        if let d = parseISO(s) { return formatISO(d) }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
            df.dateFormat = fmt
            if let d = df.date(from: s) { return formatISO(d) }
        }
        return nil
    }
}

public func isCanvasURL(_ url: URL?) -> Bool {
    (url?.host ?? "").lowercased().contains(Cfg.host.lowercased())
}

/// 自动化触发：在同步库里放一个 .sync-now 文件 → 启动/定时检查时触发一次同步（用完即删）
public func consumeSyncRequest() -> Bool {
    let marker = syncRoot.appendingPathComponent(".sync-now")
    guard FileManager.default.fileExists(atPath: marker.path) else { return false }
    try? FileManager.default.removeItem(at: marker)
    log("检测到 .sync-now，触发一次同步")
    return true
}

public func sanitizeName(_ s: String) -> String {
    let bad = CharacterSet(charactersIn: "/:*?\"<>|")
    return s.components(separatedBy: bad).joined(separator: "／")
}

/// Title Case：全小写后逐词首字母大写，保留短介词/连词小写
public func titleCased(_ s: String) -> String {
    let small: Set<String> = ["a", "an", "and", "of", "the", "in", "to", "for", "on", "at", "by", "with", "&", "into"]
    let words = s.lowercased().split(separator: " ").map(String.init)
    var out: [String] = []
    for (i, w) in words.enumerated() {
        if i > 0 && i < words.count - 1 && small.contains(w) {
            out.append(w)
        } else if let f = w.first {
            out.append(f.uppercased() + w.dropFirst())
        }
    }
    return out.joined(separator: " ")
}

/// 显示名：去尾部括号段 → Title Case → 超长截断
public func shortName(_ raw: String) -> String {
    var s = raw
    while let r = s.range(of: #"[\(（][^\(\)（）]*[\)）]\s*$"#, options: .regularExpression) {
        s.removeSubrange(r)
        s = s.trimmingCharacters(in: .whitespaces)
    }
    s = titleCased(s)
    if s.count > 46 { s = String(s.prefix(44)) + "…" }
    return s
}

/// 同步库内的课程子文件夹名：由显示名自动生成
public func courseFolderName(_ display: String) -> String {
    var s = display
    while s.hasSuffix("…") || s.hasSuffix(" ") { s.removeLast() }
    s = sanitizeName(s)
    return s.isEmpty ? "Untitled Course" : s
}

public func isVideoFile(_ name: String) -> Bool {
    videoExts.contains((name as NSString).pathExtension.lowercased())
}

public func isImageFile(_ name: String) -> Bool {
    imageExts.contains((name as NSString).pathExtension.lowercased())
}

public func shouldFilterFilesSmallImage(name: String, size: Int64) -> Bool {
    guard isImageFile(name) else { return false }
    return size > 0 && size < smallImageLimitBytes
}

// MARK: - 开机自启

public enum AutoStart {
    public static var agentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/local.chester.canvasbar.plist")
    }

    public static var isEnabled: Bool {
        if FileManager.default.fileExists(atPath: agentPlist.path) { return true }
        return SMAppService.mainApp.status == .enabled
    }

    public static func set(_ on: Bool) {
        if on {
            try? SMAppService.mainApp.unregister()
            writeAgent()
        } else {
            try? SMAppService.mainApp.unregister()
            try? FileManager.default.removeItem(at: agentPlist)
            log("开机自启：已关闭")
        }
    }

    public static func syncPathIfEnabled() {
        guard FileManager.default.fileExists(atPath: agentPlist.path) else { return }
        let bundlePath = Bundle.main.bundlePath
        let stdPrefixes = ["/Applications/", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/"]
        guard stdPrefixes.contains(where: { bundlePath.hasPrefix($0) }) else { return }
        let expectedBin = bundlePath + "/Contents/MacOS/CanvasBar"
        if let dict = NSDictionary(contentsOf: agentPlist) as? [String: Any],
           let args = dict["ProgramArguments"] as? [String],
           args.first == expectedBin {
            return
        }
        writeAgent()
    }

    public static func writeAgent() {
        let bin = Bundle.main.bundlePath + "/Contents/MacOS/CanvasBar"
        let plistObj: [String: Any] = [
            "Label": "local.chester.canvasbar",
            "ProgramArguments": [bin],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
        ]
        try? FileManager.default.createDirectory(at: agentPlist.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: plistObj, format: .xml, options: 0)
            try data.write(to: agentPlist, options: .atomic)
            log("开机自启：LaunchAgent 已写入 \(agentPlist.path)")
        } catch {
            log("LaunchAgent 写入失败: \(error.localizedDescription)")
        }
    }
}

// MARK: - 单进程防双开 & 单版本守卫

@MainActor
public enum SingleInstance {
    public static func enforce() {
        guard let bid = Bundle.main.bundleIdentifier, !bid.isEmpty else { return }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        guard !others.isEmpty else { return }
        log("单实例保护：检测到已有 CanvasBar 实例运行（pid=\(others.map { String($0.processIdentifier) }.joined(separator: ","))），当前进程退出")
        flushLog()
        NSApp.terminate(nil)
    }
}

@MainActor
public enum SingleVersion {
    private static var installDirs: [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
         URL(fileURLWithPath: "/Users/Shared", isDirectory: true)]
    }

    private static var recordURL: URL { supportDir.appendingPathComponent("version-guard.json") }

    private struct Copy {
        let url: URL
        let version: String
        var key: String { url.path + "|" + version }
    }

    private static func copies() -> [Copy] {
        installDirs.compactMap { dir in
            let u = dir.appendingPathComponent("CanvasBar.app", isDirectory: true).resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: u.path) else { return nil }
            let v = Bundle(url: u)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            return Copy(url: u, version: v ?? "?")
        }
    }

    private static func ignored() -> Set<String> {
        guard let d = try? Data(contentsOf: recordURL),
              let a = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return Set(a)
    }

    private static func remember(_ keys: [String]) {
        let all = Array(ignored().union(keys))
        guard let d = try? JSONEncoder().encode(all) else { return }
        try? d.write(to: recordURL, options: .atomic)
    }

    public static func enforce(currentVersion: String) {
        let me = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let all = copies()
        guard all.contains(where: { $0.url.path == me.path }) else {
            log("版本守卫：当前副本不在标准安装目录（\(me.path)），跳过")
            return
        }
        let others = all.filter { $0.url.path != me.path }
        guard !others.isEmpty else {
            log("版本守卫：安装目录只有一份（v\(currentVersion)）")
            return
        }
        let skip = ignored()
        let todo = others.filter { !skip.contains($0.key) }
        guard !todo.isEmpty else {
            log("版本守卫：另有 \(others.count) 份副本，均已被用户标记保留")
            return
        }

        let list = todo.map { "· \($0.url.path)（v\($0.version)）" }.joined(separator: "\n")
        log("版本守卫：发现 \(todo.count) 份多余安装 → \(list.replacingOccurrences(of: "\n", with: " / "))")

        if ProcessInfo.processInfo.environment["CANVASBAR_GUARD_DRYRUN"] == "1" {
            log("版本守卫：DRYRUN，跳过弹窗")
            return
        }

        let a = NSAlert()
        a.messageText = "同一环境只保留一份 CanvasBar"
        a.informativeText = "检测到另外 \(todo.count) 份安装（当前运行 \(me.path) · v\(currentVersion)）：\n\(list)\n\n移入废纸篓会保留可撤销的副本，不影响当前这份。"
        a.addButton(withTitle: "移入废纸篓")
        a.addButton(withTitle: "保留，不再提示")
        let choice = showTopAlert(a)

        guard choice == .alertFirstButtonReturn else {
            remember(todo.map(\.key))
            log("版本守卫：用户选择保留 \(todo.map(\.url.path).joined(separator: ", "))")
            return
        }
        for c in todo {
            do {
                try FileManager.default.trashItem(at: c.url, resultingItemURL: nil)
                log("版本守卫：已移入废纸篓 \(c.url.path)（v\(c.version)）")
            } catch {
                log("版本守卫：移入废纸篓失败 \(c.url.path) — \(error.localizedDescription)")
            }
        }
    }
}

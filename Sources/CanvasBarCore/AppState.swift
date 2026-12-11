import AppKit
@preconcurrency import Dispatch
import Foundation

// MARK: - AppState（纯 AppKit 状态中心，零 Combine/SwiftUI 壳）

@MainActor
public final class AppState {
    public static let shared = AppState()

    private var observers: [@MainActor () -> Void] = []
    public func addObserver(_ cb: @escaping @MainActor () -> Void) {
        observers.append(cb)
    }
    private func notifyObservers() {
        for cb in observers { cb() }
    }

    public var courses: [CachedCourse] = [] { didSet { notifyObservers() } }
    public var progress: String = "" { didSet { notifyObservers() } }
    public var isSyncing: Bool = false { didSet { notifyObservers() } }
    public var lastSync: Date? { didSet { notifyObservers() } }
    public var upcoming: [UpcomingEvent] = [] { didSet { notifyObservers() } }
    public var autoStartOn: Bool = AutoStart.isEnabled { didSet { notifyObservers() } }
    public var skipVideos: Bool = true
    public var skipBig: Bool = true
    public var ddlDone: [String] = [] { didSet { notifyObservers() } }
    public var newFiles: [Int64: [String]] = [:] { didSet { notifyObservers() } }
    public var syncDisabled: Set<Int64> = []
    public var manualDdl: [ManualDdl] = [] { didSet { notifyObservers() } }
    public var manifest: Manifest = [:]
    public var links: LinkMap = [:]
    public var libTree: [Int64: [LibEntry]] = [:]
    public var notifiedDdlKeys: Set<String> = []
    public var lastUpdateCheck: Date?
    public var availableUpdateVersion: String? { didSet { notifyObservers() } }
    public var authState: AuthHealth = .unknown { didSet { notifyObservers() } }

    private var libRefreshInFlight = false
    public private(set) var libLastRefresh: Date?
    private var libCourseRefreshedAt: [Int64: Date] = [:]
    private var libCourseInFlight: Set<Int64> = []

    private init() {
        loadCache()
        migrateFoldersIfNeeded()
        reloadManifest()
        reloadLinks()
    }

    /// v2 迁移：课程子文件夹名统一 = 显示名
    public func migrateFoldersIfNeeded() {
        guard !courses.isEmpty else { return }
        var used = Set<String>()
        let fixed = courses.map { c -> CachedCourse in
            var f = courseFolderName(c.name)
            var n = 2
            while used.contains(f) {
                f = courseFolderName(c.name) + " \(n)"
                n += 1
            }
            used.insert(f)
            return CachedCourse(id: c.id, name: c.name, folder: f)
        }
        if fixed != courses {
            courses = fixed
            saveCourses()
        }
    }

    public var lastSyncText: String {
        guard let d = lastSync else { return "尚未同步" }
        return "上次同步 " + DateFmt.formatFullDue(d)
    }

    public var manualEvents: [UpcomingEvent] { manualDdl.map(\.event) }

    public func isManualDdl(_ e: UpcomingEvent) -> Bool {
        (e.evid ?? "").hasPrefix("manual-")
    }

    public var activeUpcoming: [UpcomingEvent] {
        (upcoming + manualEvents).filter { e in
            if e.submitted == true { return false }
            return !ddlDone.contains(e.id)
        }
    }

    public var upcomingSoon: [UpcomingEvent] {
        activeUpcoming
            .filter { ($0.daysLeft ?? -1) >= 0 }
            .sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
    }

    public var nearestDays: Int? { upcomingSoon.first?.daysLeft }

    public var newTotal: Int { newFiles.values.reduce(0) { $0 + $1.count } }

    public func ddlText(for e: UpcomingEvent) -> String {
        let d = e.daysLeft ?? 0
        let tag = d == 0 ? "今天" : "\(d)天后"
        let ctag = courses.first { String($0.id) == e.context }?.name ?? ""
        let prefix = ctag.isEmpty ? "" : "\(ctag)："
        let mark = isManualDdl(e) ? "✍️ " : ""
        return "\(mark)\(e.shortDueText) · \(prefix)\(e.title)（\(tag)）"
    }

    public func ddlFullText(for e: UpcomingEvent) -> String {
        let d = e.daysLeft ?? 0
        let tag = d == 0 ? "今天截止" : "还有 \(d) 天"
        let ctag = courses.first { String($0.id) == e.context }?.name ?? ""
        let prefix = ctag.isEmpty ? "" : "\(ctag)："
        let mark = isManualDdl(e) ? "✍️ 手动 · " : ""
        return "\(mark)\(e.dueText) · \(prefix)\(e.title)（\(tag)）"
    }

    // MARK: 用户操作（DDL / 未读 / 同步开关 / 过滤）

    public func markDdlDone(_ e: UpcomingEvent) {
        if !ddlDone.contains(e.id) { ddlDone.append(e.id) }
        log("DDL 已标记提交: \(e.title)")
        saveState()
    }

    public func restoreDdlDone() {
        ddlDone = []
        saveState()
    }

    public func appendNewFiles(courseId: Int64, names: [String]) {
        guard !names.isEmpty else { return }
        var cur = newFiles[courseId] ?? []
        var seen = Set(cur)
        for n in names where !seen.contains(n) {
            seen.insert(n)
            cur.append(n)
        }
        if cur.count > 50 { cur = Array(cur.suffix(50)) }
        newFiles[courseId] = cur
    }

    public func clearNewFile(_ courseId: Int64, _ name: String) {
        guard var list = newFiles[courseId] else { return }
        let before = list.count
        list.removeAll { $0 == name }
        guard list.count != before else { return }
        if list.isEmpty {
            newFiles.removeValue(forKey: courseId)
        } else {
            newFiles[courseId] = list
        }
        saveState()
    }

    public func clearNew(_ id: Int64) {
        guard newFiles[id] != nil else { return }
        newFiles[id] = nil
        saveState()
    }

    public func clearAllNew() {
        newFiles = [:]
        saveState()
    }

    public func setSyncEnabled(_ id: Int64, _ on: Bool) {
        if on { syncDisabled.remove(id) } else { syncDisabled.insert(id) }
        saveState()
    }

    public func setSkipVideos(_ v: Bool) { skipVideos = v; saveState() }
    public func setSkipBig(_ v: Bool) { skipBig = v; saveState() }

    public func updateCourseDisplayName(courseId: Int64, name: String?) {
        Cfg.setDisplayOverride(courseId: courseId, name: name)
        guard let idx = courses.firstIndex(where: { $0.id == courseId }) else { return }
        let old = courses[idx]
        let newName = Cfg.displayOverride(for: courseId) ?? old.name
        if newName != old.name {
            courses[idx] = CachedCourse(id: old.id, name: newName, folder: old.folder)
            saveCourses()
        }
    }

    // MARK: 课程文件菜单树

    public struct MenuFile: Identifiable, Hashable, Sendable {
        public let fid: String
        public let name: String
        public let path: String
        public var id: String { fid }
    }

    public func isNewFile(_ courseId: Int64, _ name: String) -> Bool {
        newFiles[courseId]?.contains(name) ?? false
    }

    public func linksFor(_ courseId: Int64) -> [ExternalLink] {
        links[String(courseId)] ?? []
    }

    public func menuFiles(for courseId: Int64) -> [MenuFile] {
        (manifest[String(courseId)] ?? [:]).map { fid, f in
            MenuFile(fid: fid,
                     name: f.name.isEmpty ? (f.path as NSString).lastPathComponent : f.name,
                     path: f.path)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func readManifest() -> Manifest {
        guard let data = try? Data(contentsOf: supportDir.appendingPathComponent("manifest.json")),
              let m = try? JSONDecoder().decode(Manifest.self, from: data) else { return [:] }
        return m
    }

    public static func writeManifest(_ m: Manifest) {
        if let data = try? JSONEncoder().encode(m) {
            try? data.write(to: supportDir.appendingPathComponent("manifest.json"), options: .atomic)
        }
    }

    public func reloadManifest() {
        manifest = Self.readManifest()
    }

    public func reloadLinks() {
        guard let data = try? Data(contentsOf: supportDir.appendingPathComponent("links.json")),
              let m = try? JSONDecoder().decode(LinkMap.self, from: data) else {
            links = [:]
            return
        }
        links = m
    }

    public static func saveLinksMap(_ m: LinkMap) {
        if let data = try? JSONEncoder().encode(m) {
            try? data.write(to: supportDir.appendingPathComponent("links.json"), options: .atomic)
        }
    }

    public func menuNodes(for c: CachedCourse) -> [MenuNode] {
        if let entries = libTree[c.id] {
            return Self.buildTree(entries, courseRoot: c.url)
        }
        return menuFiles(for: c.id).map {
            MenuNode(id: "f:" + $0.fid, name: $0.name, path: $0.path, fid: $0.fid, isDir: false, children: [])
        }
    }

    public static func buildTree(_ entries: [LibEntry], courseRoot: URL) -> [MenuNode] {
        final class Dir {
            var files: [(name: String, path: String)] = []
            var subs: [String: Dir] = [:]
        }
        let root = Dir()
        for e in entries {
            var cur = root
            for d in e.dirs {
                if let n = cur.subs[d] { cur = n } else { let n = Dir(); cur.subs[d] = n; cur = n }
            }
            cur.files.append((e.name, e.path))
        }
        func build(_ d: Dir, _ prefix: [String]) -> [MenuNode] {
            var dirsOut: [MenuNode] = []
            for (name, sub) in d.subs {
                let p = prefix + [name]
                let dirURL = p.reduce(courseRoot) { $0.appendingPathComponent($1, isDirectory: true) }
                dirsOut.append(MenuNode(id: "d:" + p.joined(separator: "/"), name: name,
                                        path: dirURL.path, fid: nil, isDir: true, children: build(sub, p)))
            }
            dirsOut.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var filesOut: [MenuNode] = d.files.map {
                MenuNode(id: "f:" + (prefix + [$0.name]).joined(separator: "/"),
                         name: $0.name, path: $0.path, fid: nil, isDir: false, children: [])
            }
            filesOut.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return dirsOut + filesOut
        }
        return build(root, [])
    }

    // MARK: 磁盘目录扫描（DispatchWorkItem 真实超时，零轮询）

    public nonisolated static let ignoredScanDirNames: Set<String> = [
        "node_modules", ".venv", "venv", "__pycache__", ".git", ".hg", ".svn",
        "dist", "build", ".build", ".next", ".nuxt", "target", "Pods",
        "DerivedData", ".cache", ".pytest_cache", ".mypy_cache", ".tox",
        ".ipynb_checkpoints", "site-packages", "vendor",
    ]
    public nonisolated static let ignoredScanBundleExts: Set<String> = [
        "app", "xcodeproj", "xcworkspace", "framework", "playground",
        "photoslibrary", "bundle", "kext",
    ]

    public nonisolated static func shouldSkipScanDirectory(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if ignoredScanDirNames.contains(name) { return true }
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && ignoredScanBundleExts.contains(ext)
    }

    public nonisolated static func scanTree(_ root: URL) -> [LibEntry] {
        var out: [LibEntry] = []
        let fm = FileManager.default
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                                     options: [.skipsHiddenFiles]) else { return out }
        let rootPath = root.standardizedFileURL.path
        var seen = 0
        for case let u as URL in en {
            seen += 1
            if seen > 30000 || out.count >= 4000 { break }
            guard let rv = try? u.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]) else { continue }
            if rv.isDirectory == true {
                if shouldSkipScanDirectory(u) { en.skipDescendants() }
                continue
            }
            guard rv.isRegularFile == true else { continue }
            if u.lastPathComponent == ".DS_Store" { continue }
            let p = u.standardizedFileURL.path
            guard p.hasPrefix(rootPath + "/") else { continue }
            let comps = String(p.dropFirst(rootPath.count + 1)).split(separator: "/").map(String.init)
            guard let name = comps.last, comps.count <= 12 else { continue }
            out.append(LibEntry(dirs: Array(comps.dropLast()), name: name, path: p))
        }
        return out
    }

    public func scanTreeAsync(_ root: URL, timeout: TimeInterval = 8) async -> [LibEntry]? {
        await withCheckedContinuation { cont in
            let lock = NSLock()
            var finished = false
            let timer = DispatchWorkItem {
                lock.lock()
                let shouldResume = !finished
                finished = true
                lock.unlock()
                if shouldResume { cont.resume(returning: nil) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
            DispatchQueue.global(qos: .utility).async {
                let res = Self.scanTree(root)
                timer.cancel()
                lock.lock()
                let shouldResume = !finished
                finished = true
                lock.unlock()
                if shouldResume { cont.resume(returning: res) }
            }
        }
    }

    public func applyCourseScan(courseId: Int64, entries: [LibEntry]) {
        libTree[courseId] = entries
        let now = Date()
        libCourseRefreshedAt[courseId] = now
        libLastRefresh = now
    }

    public func refreshCourse(_ course: CachedCourse, force: Bool = false) async {
        guard !libCourseInFlight.contains(course.id) else { return }
        if !force, let last = libCourseRefreshedAt[course.id], Date().timeIntervalSince(last) < 30 { return }
        libCourseInFlight.insert(course.id)
        defer { libCourseInFlight.remove(course.id) }
        if let entries = await scanTreeAsync(course.url) {
            libTree[course.id] = entries
            libCourseRefreshedAt[course.id] = Date()
        }
    }

    public func refreshLibrary(force: Bool = false) async {
        if libRefreshInFlight { return }
        if !force, let last = libLastRefresh, Date().timeIntervalSince(last) < 1.5 { return }
        libRefreshInFlight = true
        libLastRefresh = Date()
        defer { libRefreshInFlight = false }
        let snapshot = courses.map { ($0.id, $0.url) }
        var total = 0
        let now = Date()
        for (id, url) in snapshot {
            if let entries = await scanTreeAsync(url) {
                libTree[id] = entries
                libCourseRefreshedAt[id] = now
                total += entries.count
            }
        }
        log("文件树刷新: \(snapshot.count) 门课 / \(total) 个文件")
    }

    // MARK: 打开 / 定位节点（单文件消未读）

    public func openNode(_ course: CachedCourse, _ n: MenuNode) {
        let name = n.name.isEmpty ? ((n.path ?? "") as NSString).lastPathComponent : n.name
        guard !name.isEmpty else { return }
        if let p = n.path, FileManager.default.fileExists(atPath: p) {
            NSWorkspace.shared.open(URL(fileURLWithPath: p))
            log("菜单打开文件: \(name)")
            clearNewFile(course.id, name)
            return
        }
        Task { @MainActor in
            if let p = await healedPath(for: course, n) {
                log("菜单打开（路径自愈）: \(name) → \(p)")
                NSWorkspace.shared.open(URL(fileURLWithPath: p))
                clearNewFile(course.id, name)
            } else {
                log("菜单打开失败（未找到）: \(name) @ \(course.url.path)")
                let a = NSAlert()
                a.messageText = "找不到「\(name)」"
                a.informativeText = "文件可能已被改名或删除。已为你打开课程文件夹。"
                a.addButton(withTitle: "好")
                showTopAlert(a)
                NSWorkspace.shared.open(course.url)
            }
        }
    }

    public func revealNode(_ course: CachedCourse, _ n: MenuNode) {
        let name = n.name.isEmpty ? ((n.path ?? "") as NSString).lastPathComponent : n.name
        guard !name.isEmpty else { return }
        if let p = n.path, FileManager.default.fileExists(atPath: p) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
            log("菜单在 Finder 显示: \(name)")
            return
        }
        Task { @MainActor in
            if let p = await healedPath(for: course, n) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
                log("菜单在 Finder 显示（路径自愈）: \(name) → \(p)")
            } else {
                log("菜单定位失败（未找到）: \(name) @ \(course.url.path)")
                let a = NSAlert()
                a.messageText = "找不到「\(name)」"
                a.informativeText = "文件可能已被改名或删除。已为你打开课程文件夹。"
                a.addButton(withTitle: "好")
                showTopAlert(a)
                NSWorkspace.shared.open(course.url)
            }
        }
    }

    public func healedPath(for course: CachedCourse, _ n: MenuNode) async -> String? {
        let name = n.name.isEmpty ? ((n.path ?? "") as NSString).lastPathComponent : n.name
        guard !name.isEmpty else { return nil }
        if let p = n.path, FileManager.default.fileExists(atPath: p) { return p }
        let dir = course.url
        let found: String? = await Task.detached(priority: .userInitiated) {
            Self.findByName(in: dir, name)
        }.value
        guard let p = found else { return nil }
        if !n.isDir {
            let cid = String(course.id)
            let fid = n.fid
            if var cm = manifest[cid] {
                let key = fid ?? cm.first(where: { $0.value.name == name })?.key
                if let key, var e = cm[key] {
                    e.path = p
                    cm[key] = e
                    manifest[cid] = cm
                    Self.writeManifest(manifest)
                }
            }
        }
        return p
    }

    public nonisolated static func findByName(in root: URL, _ name: String) -> String? {
        guard let en = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return nil }
        for case let u as URL in en where u.lastPathComponent == name {
            return u.path
        }
        return nil
    }

    // MARK: 手动 DDL

    public func addManualDdl(title: String, courseId: Int64, date: Date) {
        addManualDdl(title: title, courseId: courseId, dueISO: DateFmt.formatISO(date))
    }

    public func addManualDdl(title: String, courseId: Int64, dueISO raw: String) {
        let due = DateFmt.parseLooseISO(raw) ?? raw
        if !manualDdl.contains(where: { $0.title == title && $0.courseId == courseId && $0.due == due }) {
            manualDdl.append(ManualDdl(title: title, courseId: courseId, due: due))
        }
        log("手动 DDL 添加: \(title) [课程 \(courseId)] due=\(due)")
        saveState()
    }

    public func updateManualDdl(uid: String, title: String, courseId: Int64, date: Date) {
        guard let idx = manualDdl.firstIndex(where: { $0.uid == uid }) else { return }
        let due = DateFmt.formatISO(date)
        manualDdl[idx].title = title
        manualDdl[idx].courseId = courseId
        manualDdl[idx].due = due
        log("手动 DDL 更新: \(title) [课程 \(courseId)] due=\(due)")
        saveState()
    }

    public func removeManualDdl(_ e: UpcomingEvent) {
        guard let eid = e.evid, eid.hasPrefix("manual-") else { return }
        let uid = String(eid.dropFirst("manual-".count))
        manualDdl.removeAll { $0.uid == uid }
        ddlDone.removeAll { $0 == e.id }
        log("手动 DDL 删除: \(e.title)")
        saveState()
    }

    public func removeManualDdl(uid: String) {
        manualDdl.removeAll { $0.uid == uid }
        ddlDone.removeAll { $0 == "manual-\(uid)" }
        saveState()
    }

    public func consumeAddDdlHook() {
        let marker = syncRoot.appendingPathComponent(".add-ddl")
        guard let data = try? Data(contentsOf: marker) else { return }
        try? FileManager.default.removeItem(at: marker)
        var items: [[String: Any]] = []
        if let one = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            items = [one]
        } else if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            items = arr
        }
        var n = 0
        for it in items {
            guard let title = (it["title"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty, let due = it["due"] as? String, !due.isEmpty else { continue }
            var cid: Int64 = 0
            if let v = it["courseId"] as? NSNumber { cid = v.int64Value }
            else if let v = it["courseId"] as? String { cid = Int64(v) ?? 0 }
            addManualDdl(title: title, courseId: cid, dueISO: due)
            n += 1
        }
        log("检测到 .add-ddl：添加 \(n) 条手动 DDL")
    }

    // MARK: 持久化

    public func loadCache() {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: supportDir.appendingPathComponent("courses.json")),
           let list = try? JSONDecoder().decode([CachedCourse].self, from: data) {
            courses = list
        }
        if let data = try? Data(contentsOf: supportDir.appendingPathComponent("state.json")),
           let st = try? JSONDecoder().decode(SyncState.self, from: data) {
            lastSync = st.lastSync
            upcoming = st.upcoming ?? []
            if let v = st.skipVideos { skipVideos = v }
            if let v = st.skipBig { skipBig = v }
            ddlDone = st.ddlDone ?? []
            var nf: [Int64: [String]] = [:]
            for (k, v) in st.newFiles ?? [:] {
                if let kid = Int64(k) {
                    var seen = Set<String>()
                    let deduped = v.filter { seen.insert($0).inserted }
                    if !deduped.isEmpty { nf[kid] = deduped }
                }
            }
            newFiles = nf
            syncDisabled = Set(st.syncDisabled ?? [])
            manualDdl = st.manual ?? []
            notifiedDdlKeys = Set(st.notifiedDdlKeys ?? [])
            lastUpdateCheck = st.lastUpdateCheck
            latestKnownVersion = st.latestKnownVersion
        }
    }

    public var latestKnownVersion: String?

    public func saveCourses() {
        if let data = try? JSONEncoder().encode(courses) {
            try? data.write(to: supportDir.appendingPathComponent("courses.json"), options: .atomic)
        }
    }

    public func saveState() {
        let st = SyncState(
            lastSync: lastSync,
            upcoming: upcoming,
            skipVideos: skipVideos,
            skipBig: skipBig,
            ddlDone: ddlDone,
            newFiles: Dictionary(uniqueKeysWithValues: newFiles.map { (String($0.key), $0.value) }),
            syncDisabled: Array(syncDisabled).sorted(),
            manual: manualDdl,
            notifiedDdlKeys: Array(notifiedDdlKeys).sorted(),
            lastUpdateCheck: lastUpdateCheck,
            latestKnownVersion: availableUpdateVersion ?? latestKnownVersion
        )
        if let data = try? JSONEncoder().encode(st) {
            try? data.write(to: supportDir.appendingPathComponent("state.json"), options: .atomic)
        }
    }
}

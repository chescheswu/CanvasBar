@preconcurrency import Dispatch
import Foundation
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 原生并发同步引擎

@MainActor
public final class SyncEngine {
    public static let shared = SyncEngine()
    public var state: AppState { AppState.shared }

    private init() {}

    // MARK: 心跳保活

    public func keepAlive() async {
        guard !state.isSyncing else { return }
        if Cfg.useApiToken {
            if await CanvasClient.shared.verifySelf() {
                state.authState = .tokenMode
                NotificationManager.shared.resetAuthExpiredThrottle()
                log("心跳: OK（API Token 模式）")
            } else {
                state.authState = .expired
                NotificationManager.shared.notifyAuthExpiredIfNeeded()
                log("心跳: API Token 验证失败")
            }
            return
        }

        if await CanvasClient.shared.verifySelf() {
            state.authState = .connected
            NotificationManager.shared.resetAuthExpiredThrottle()
            log("心跳: OK（原生 Cookie 续期）")
            return
        }

        log("心跳: 原生会话已失效，尝试按需静默重登…")
        if await AuthManager.shared.silentRelogin() {
            state.authState = .connected
            NotificationManager.shared.resetAuthExpiredThrottle()
            log("心跳: 静默重登成功")
        } else {
            state.authState = .expired
            NotificationManager.shared.notifyAuthExpiredIfNeeded()
            log("心跳: 静默重登失败（保持现状，下次同步或用户点登录再试）")
        }
    }

    // MARK: 同步主流程

    public func syncAll(only: Set<Int64>? = nil, userInitiated: Bool = false) async {
        guard !state.isSyncing else { log("已有同步进行中，跳过"); return }
        state.isSyncing = true
        defer {
            state.isSyncing = false
            state.saveState()
        }

        log("=== 同步开始 ===\(only == nil ? "" : " 仅课程 \(only!.map(String.init).joined(separator: ","))") 库=\(syncRoot.path)")
        do {
            state.progress = "检查 Canvas 会话…"
            var loggedIn = await CanvasClient.shared.verifySelf()
            if !loggedIn && !Cfg.useApiToken {
                loggedIn = await AuthManager.shared.silentRelogin()
            }
            guard loggedIn else {
                state.authState = .expired
                state.progress = "⚠️ 会话已过期：请重新登录"
                NotificationManager.shared.notifyAuthExpiredIfNeeded()
                if userInitiated && !Cfg.useApiToken {
                    AuthManager.shared.showLogin()
                }
                return
            }

            state.authState = Cfg.useApiToken ? .tokenMode : .connected
            NotificationManager.shared.resetAuthExpiredThrottle()

            state.progress = "获取课程与待办…"
            async let upcomingTask: [UpcomingEvent]? = only == nil ? (try? await CanvasClient.shared.fetchUpcoming()) : nil
            async let remoteTask = CanvasClient.shared.fetchCourses()

            let (ups, remote) = try await (upcomingTask, remoteTask)
            if let ups {
                state.upcoming = ups
                log("DDL 获取 \(ups.count) 条（未提交/未忽略 \(state.upcomingSoon.count) 条）")
            }

            log("课程数 \(remote.count)")
            guard !remote.isEmpty else {
                state.progress = "⚠️ 未取到课程"
                return
            }

            // 合并课程列表
            var merged: [CachedCourse] = []
            var usedFolders = Set<String>()
            func uniqueFolder(_ display: String) -> String {
                var f = courseFolderName(display)
                var n = 2
                while usedFolders.contains(f) {
                    f = courseFolderName(display) + " \(n)"
                    n += 1
                }
                usedFolders.insert(f)
                return f
            }
            for (id, name) in remote {
                let display = Cfg.displayOverride(for: id) ?? shortName(name)
                merged.append(CachedCourse(id: id, name: display, folder: uniqueFolder(display)))
            }
            for old in state.courses where !merged.contains(where: { $0.id == old.id }) {
                merged.append(CachedCourse(id: old.id, name: old.name, folder: uniqueFolder(old.name)))
            }
            state.courses = merged
            state.saveCourses()

            for c in merged {
                try? FileManager.default.createDirectory(at: c.url, withIntermediateDirectories: true)
            }

            var manifest: Manifest = [:]
            let rootPrefix = syncRoot.path + "/"
            for (k, cm) in AppState.readManifest() {
                manifest[k] = cm.filter { $0.value.path.hasPrefix(rootPrefix) }
            }
            var linksMap = state.links

            let targetCourses: [(CachedCourse, String)] = remote.compactMap { id, rawName in
                guard let c = merged.first(where: { $0.id == id }) else { return nil }
                if let only, !only.contains(id) { return nil }
                return (c, rawName)
            }

            var added = 0, updated = 0, kept = 0, nManifest = 0
            var nSkipVideo = 0, nSkipBig = 0, nSkipCourse = 0, failed = 0
            var newSummary: [(String, Int)] = []

            let enabledCourses = targetCourses.filter { c, rawName in
                if state.syncDisabled.contains(c.id) {
                    nSkipCourse += 1
                    log("课程 \(c.id) \(rawName): 未勾选，本轮跳过")
                    return false
                }
                return true
            }

            // 限流并发同步课程（最多 3 门并行）
            let skipVideos = state.skipVideos
            let skipBig = state.skipBig
            let autoCategorize = Cfg.autoCategorize

            var idx = 0
            while idx < enabledCourses.count {
                let batch = Array(enabledCourses[idx..<min(idx + 3, enabledCourses.count)])
                idx += 3
                let names = batch.map { $0.0.name }.joined(separator: "、")
                state.progress = "同步「\(names)」…"

                let batchResults = await withTaskGroup(of: CourseSyncOutcome.self) { group in
                    for (course, rawName) in batch {
                        let initialCM = manifest[String(course.id)] ?? [:]
                        group.addTask {
                            await Self.syncSingleCourse(
                                course: course,
                                rawName: rawName,
                                existingManifest: initialCM,
                                skipVideos: skipVideos,
                                skipBig: skipBig,
                                autoCategorize: autoCategorize
                            )
                        }
                    }
                    var out: [CourseSyncOutcome] = []
                    for await res in group { out.append(res) }
                    return out
                }

                for outcome in batchResults {
                    manifest[String(outcome.course.id)] = outcome.updatedManifest
                    if outcome.allSourcesOK || !outcome.links.isEmpty {
                        linksMap[String(outcome.course.id)] = outcome.links
                    }
                    if let entries = outcome.libEntries {
                        state.applyCourseScan(courseId: outcome.course.id, entries: entries)
                    }
                    if !outcome.newFileNames.isEmpty {
                        state.appendNewFiles(courseId: outcome.course.id, names: outcome.newFileNames)
                        newSummary.append((outcome.course.name, outcome.newFileNames.count))
                    }
                    added += outcome.added
                    updated += outcome.updated
                    kept += outcome.kept
                    nManifest += outcome.nManifest
                    nSkipVideo += outcome.nSkipVideo
                    nSkipBig += outcome.nSkipBig
                    failed += outcome.failed
                }

                AppState.writeManifest(manifest)
            }

            AppState.saveLinksMap(linksMap)
            state.reloadManifest()
            state.reloadLinks()
            state.lastSync = Date()

            var parts = ["新增 \(added)"]
            if updated > 0 { parts.append("更新 \(updated)") }
            parts.append("已在库 \(kept + nManifest)")
            if nSkipVideo + nSkipBig > 0 { parts.append("跳过 \(nSkipVideo + nSkipBig)") }
            if nSkipCourse > 0 { parts.append("未勾选 \(nSkipCourse) 门") }
            let summary = parts.joined(separator: "，")
            state.progress = failed == 0
                ? "✅ 完成：\(summary)"
                : "⚠️ 完成：\(summary)，失败 \(failed)（见 log.txt）"
            log("=== 同步结束 added=\(added) updated=\(updated) kept=\(kept) manifest=\(nManifest) skippedVideo=\(nSkipVideo) skippedBig=\(nSkipBig) skippedCourse=\(nSkipCourse) failed=\(failed) ===")

            if added + updated > 0 {
                NotificationManager.shared.notifyNewFiles(totalCount: added + updated, courseSummaries: newSummary)
            }
            NotificationManager.shared.checkDdlReminders()
        } catch {
            state.progress = "❌ \(error.localizedDescription)"
            log("同步异常: \(error.localizedDescription)")
        }
    }

    // MARK: 单课同步工作单元

    private struct CourseSyncOutcome: Sendable {
        let course: CachedCourse
        var updatedManifest: [String: ManFile]
        let links: [ExternalLink]
        let allSourcesOK: Bool
        let libEntries: [LibEntry]?
        var newFileNames: [String] = []
        var added = 0
        var updated = 0
        var kept = 0
        var nManifest = 0
        var nSkipVideo = 0
        var nSkipBig = 0
        var failed = 0
    }

    private nonisolated static func syncSingleCourse(
        course: CachedCourse,
        rawName: String,
        existingManifest: [String: ManFile],
        skipVideos: Bool,
        skipBig: Bool,
        autoCategorize: Bool
    ) async -> CourseSyncOutcome {
        let fetched = await CanvasClient.shared.fetchCourseContent(courseId: course.id)
        log("课程 \(course.id) \(rawName): 共 \(fetched.files.count) 个文件条目，外部链接 \(fetched.links.count) 条")

        var cm = existingManifest
        if fetched.allSourcesOK {
            let srcFids = Set(fetched.files.map { String($0.id) })
            let stale = cm.keys.filter { !srcFids.contains($0) }
            if !stale.isEmpty {
                log("  记录清理(\(course.id)): 移除 \(stale.count) 条不再同步的条目")
                for k in stale { cm.removeValue(forKey: k) }
            }
        } else {
            log("  ⚠️ 部分源请求失败，跳过本轮 stale 记录清理(\(course.id))")
        }

        let syncDir = course.url
        try? FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)

        var index: [String: [(size: Int64, mtime: TimeInterval, path: String)]] = [:]
        var libEntries: [LibEntry]? = nil

        if let scan = await scanCourseDirRichAsync(syncDir) {
            index = scan.index
            libEntries = scan.entries
            log("  目录索引(\(course.id)): \(index.count) 个文件名 / \(scan.entries.count) 个文件")
        } else if let names = await shallowListAsync(syncDir) {
            for n in names {
                let p = syncDir.appendingPathComponent(n).path
                index[n] = [(0, 0, p)]
            }
        }

        var outcome = CourseSyncOutcome(
            course: course,
            updatedManifest: cm,
            links: fetched.links,
            allSourcesOK: fetched.allSourcesOK,
            libEntries: libEntries
        )
        var consumed = Set<String>()
        var extraEntries: [LibEntry] = []
        let bigLimit = Int64(bigFileLimitMB) * 1024 * 1024
        let rootPath = syncDir.standardizedFileURL.path

        func recordLibEntry(for url: URL) {
            let p = url.standardizedFileURL.path
            guard p.hasPrefix(rootPath + "/") else { return }
            let comps = String(p.dropFirst(rootPath.count + 1)).split(separator: "/").map(String.init)
            guard let name = comps.last, comps.count <= 12 else { return }
            if !(libEntries ?? []).contains(where: { $0.path == p }) && !extraEntries.contains(where: { $0.path == p }) {
                extraEntries.append(LibEntry(dirs: Array(comps.dropLast()), name: name, path: p))
            }
        }

        for f in fetched.files {
            let key = String(f.id)

            // 1) manifest 命中且文件仍在磁盘
            if var m = cm[key], FileManager.default.fileExists(atPath: m.path) {
                if m.name.hasSuffix(".webloc") && skipKind(name: f.name ?? m.name, size: f.remoteSize ?? m.size, skipVideos: skipVideos, skipBig: skipBig, bigLimit: bigLimit) == nil {
                    cm.removeValue(forKey: key)
                } else {
                    consumed.insert(m.path)
                    let (curMtime, curSize) = fileStat(m.path)
                    var remoteUpdated = f.remoteUpdatedAt
                    var remoteSize = f.remoteSize
                    var resolvedLink = f.directURL
                    // 仅当缺失远端更新时间且非 .webloc 时，如已有 files 元数据则直接比较；否则跳过额外 API 请求以保持高速
                    let decision = UpdatePolicy.decide(
                        manifestEntry: m,
                        remoteUpdatedAt: remoteUpdated,
                        remoteSize: remoteSize,
                        currentLocalMtime: curMtime,
                        currentLocalSize: curSize
                    )
                    switch decision {
                    case .keepExisting(let backfillMeta):
                        if backfillMeta {
                            m.remoteUpdatedAt = remoteUpdated ?? ""
                            m.localMtime = curMtime
                            m.localSize = curSize
                            cm[key] = m
                        }
                        outcome.nManifest += 1
                        continue
                    case .overwriteInPlace:
                        if resolvedLink == nil {
                            let meta = await CanvasClient.shared.resolveFileMeta(fileId: f.id)
                            resolvedLink = meta.link
                            if remoteUpdated == nil { remoteUpdated = meta.updatedAt }
                            if remoteSize == nil { remoteSize = meta.size }
                        }
                        if let linkStr = resolvedLink, let url = URL(string: linkStr) {
                            do {
                                let dest = try await CanvasClient.shared.downloadFile(url: url, to: URL(fileURLWithPath: m.path))
                                let (nm, ns) = fileStat(dest.path)
                                cm[key] = ManFile(
                                    name: dest.lastPathComponent,
                                    size: ns ?? m.size,
                                    path: dest.path,
                                    remoteUpdatedAt: remoteUpdated,
                                    localMtime: nm,
                                    localSize: ns
                                )
                                outcome.updated += 1
                                outcome.newFileNames.append(dest.lastPathComponent)
                                log("覆盖更新(未修改) fid=\(f.id) \(dest.lastPathComponent)")
                            } catch {
                                outcome.failed += 1
                                log("更新失败 fid=\(f.id) \(m.name): \(error.localizedDescription)")
                            }
                        } else {
                            outcome.nManifest += 1
                        }
                        continue
                    case .saveVersionedCopy(let newFileName):
                        if resolvedLink == nil {
                            let meta = await CanvasClient.shared.resolveFileMeta(fileId: f.id)
                            resolvedLink = meta.link
                            if remoteUpdated == nil { remoteUpdated = meta.updatedAt }
                            if remoteSize == nil { remoteSize = meta.size }
                        }
                        if let linkStr = resolvedLink, let url = URL(string: linkStr) {
                            let parent = URL(fileURLWithPath: m.path).deletingLastPathComponent()
                            let target = uniqueDestURL(dir: parent, fileId: f.id, name: newFileName)
                            do {
                                let dest = try await CanvasClient.shared.downloadFile(url: url, to: target)
                                let (nm, ns) = fileStat(dest.path)
                                cm[key] = ManFile(
                                    name: dest.lastPathComponent,
                                    size: ns ?? 0,
                                    path: dest.path,
                                    remoteUpdatedAt: remoteUpdated,
                                    localMtime: nm,
                                    localSize: ns
                                )
                                recordLibEntry(for: dest)
                                outcome.updated += 1
                                outcome.newFileNames.append(dest.lastPathComponent)
                                log("保留旧版批注，另存新版 fid=\(f.id) \(dest.lastPathComponent)")
                            } catch {
                                outcome.failed += 1
                                log("另存新版失败 fid=\(f.id) \(newFileName): \(error.localizedDescription)")
                            }
                        } else {
                            outcome.nManifest += 1
                        }
                        continue
                    }
                }
            }

            var fileName = f.name ?? ""
            if fileName.contains("%"), let decoded = fileName.removingPercentEncoding {
                fileName = decoded
            }
            var link = f.directURL
            var sizeHint: Int64 = f.remoteSize ?? 0
            var remoteUpdated = f.remoteUpdatedAt

            // 2) 名字已知 → 查全目录索引（用户已整理到别处）
            if !fileName.isEmpty, let hit = pickFromIndex(index, name: fileName, consumed: consumed) {
                cm[key] = ManFile(
                    name: fileName,
                    size: hit.size,
                    path: hit.path,
                    remoteUpdatedAt: remoteUpdated,
                    localMtime: hit.mtime,
                    localSize: hit.size
                )
                consumed.insert(hit.path)
                outcome.kept += 1
                continue
            }

            // 3) 缺名字或缺链接 → 解析文件元数据
            if fileName.isEmpty || link == nil {
                let meta = await CanvasClient.shared.resolveFileMeta(fileId: f.id)
                if fileName.isEmpty { fileName = meta.name ?? "" }
                if link == nil { link = meta.link }
                if let s = meta.size { sizeHint = max(sizeHint, s) }
                if remoteUpdated == nil { remoteUpdated = meta.updatedAt }

                if !fileName.isEmpty, let hit = pickFromIndex(index, name: fileName, consumed: consumed) {
                    cm[key] = ManFile(
                        name: fileName,
                        size: hit.size,
                        path: hit.path,
                        remoteUpdatedAt: remoteUpdated,
                        localMtime: hit.mtime,
                        localSize: hit.size
                    )
                    consumed.insert(hit.path)
                    outcome.kept += 1
                    continue
                }
            }

            if fileName.isEmpty { fileName = "file-\(f.id)" }

            let targetDir = Categorizer.targetDirectory(courseRoot: syncDir, subpath: f.subpath, autoCategorize: autoCategorize)

            // 4) 过滤视频 / 超大文件
            if let kind = skipKind(name: fileName, size: sizeHint, skipVideos: skipVideos, skipBig: skipBig, bigLimit: bigLimit) {
                if kind == .video { outcome.nSkipVideo += 1 } else { outcome.nSkipBig += 1 }
                let wName = weblocPath(name: fileName, fileId: f.id, dir: targetDir).lastPathComponent
                if let hit = pickFromIndex(index, name: wName, consumed: consumed) {
                    cm[key] = ManFile(name: wName, size: hit.size, path: hit.path, remoteUpdatedAt: remoteUpdated, localMtime: hit.mtime, localSize: hit.size)
                    consumed.insert(hit.path)
                } else {
                    try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                    let wp = writeWebloc(name: fileName, fileId: f.id, courseId: course.id, dir: targetDir)
                    let (wm, ws) = fileStat(wp.path)
                    cm[key] = ManFile(name: wp.lastPathComponent, size: sizeHint, path: wp.path, remoteUpdatedAt: remoteUpdated, localMtime: wm, localSize: ws)
                    index[wp.lastPathComponent, default: []].append((sizeHint, wm ?? 0, wp.path))
                    consumed.insert(wp.path)
                    recordLibEntry(for: wp)
                }
                log("  跳过(\(kind == .video ? "视频" : "大文件")) fid=\(f.id) \(fileName)")
                continue
            }

            // 5) 下载新文件
            guard let linkStr = link, let dlURL = URL(string: linkStr) else {
                outcome.failed += 1
                log("下载失败 fid=\(f.id) \(fileName): 无法解析下载链接")
                continue
            }
            let destTarget = uniqueDestURL(dir: targetDir, fileId: f.id, name: fileName)
            do {
                let dest = try await CanvasClient.shared.downloadFile(url: dlURL, to: destTarget)
                let (nm, ns) = fileStat(dest.path)
                let finalSize = ns ?? 0
                cm[key] = ManFile(
                    name: dest.lastPathComponent,
                    size: finalSize,
                    path: dest.path,
                    remoteUpdatedAt: remoteUpdated,
                    localMtime: nm,
                    localSize: finalSize
                )
                index[dest.lastPathComponent, default: []].append((finalSize, nm ?? 0, dest.path))
                consumed.insert(dest.path)
                recordLibEntry(for: dest)
                outcome.added += 1
                outcome.newFileNames.append(dest.lastPathComponent)
                log("下载OK fid=\(f.id) \(dest.lastPathComponent)")
            } catch {
                outcome.failed += 1
                log("下载失败 fid=\(f.id) \(fileName): \(error.localizedDescription)")
            }
        }

        outcome.updatedManifest = cm
        if let base = libEntries {
            outcome = CourseSyncOutcome(
                course: outcome.course,
                updatedManifest: cm,
                links: outcome.links,
                allSourcesOK: outcome.allSourcesOK,
                libEntries: base + extraEntries,
                newFileNames: outcome.newFileNames,
                added: outcome.added,
                updated: outcome.updated,
                kept: outcome.kept,
                nManifest: outcome.nManifest,
                nSkipVideo: outcome.nSkipVideo,
                nSkipBig: outcome.nSkipBig,
                failed: outcome.failed
            )
        }
        return outcome
    }

    // MARK: 磁盘扫描与文件辅助

    private struct RichScanResult: Sendable {
        let index: [String: [(size: Int64, mtime: TimeInterval, path: String)]]
        let entries: [LibEntry]
    }

    private nonisolated static func scanCourseDirRichAsync(_ root: URL, timeout: TimeInterval = 15) async -> RichScanResult? {
        await withCheckedContinuation { cont in
            let lock = NSLock()
            var finished = false
            let timer = DispatchWorkItem {
                lock.lock()
                let go = !finished
                finished = true
                lock.unlock()
                if go { cont.resume(returning: nil) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
            DispatchQueue.global(qos: .utility).async {
                let res = scanRichSync(root)
                timer.cancel()
                lock.lock()
                let go = !finished
                finished = true
                lock.unlock()
                if go { cont.resume(returning: res) }
            }
        }
    }

    private nonisolated static func shallowListAsync(_ dir: URL, timeout: TimeInterval = 8) async -> [String]? {
        await withCheckedContinuation { cont in
            let lock = NSLock()
            var finished = false
            let timer = DispatchWorkItem {
                lock.lock()
                let go = !finished
                finished = true
                lock.unlock()
                if go { cont.resume(returning: nil) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
            DispatchQueue.global(qos: .utility).async {
                let list = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                timer.cancel()
                lock.lock()
                let go = !finished
                finished = true
                lock.unlock()
                if go { cont.resume(returning: list) }
            }
        }
    }

    private nonisolated static func scanRichSync(_ root: URL) -> RichScanResult {
        var idx: [String: [(size: Int64, mtime: TimeInterval, path: String)]] = [:]
        var entries: [LibEntry] = []
        let fm = FileManager.default
        guard let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return RichScanResult(index: idx, entries: entries) }

        let rootPath = root.standardizedFileURL.path
        var seen = 0
        for case let u as URL in en {
            seen += 1
            if seen > 30000 || entries.count >= 4000 { break }
            guard let rv = try? u.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) else { continue }
            if rv.isDirectory == true {
                if AppState.shouldSkipScanDirectory(u) { en.skipDescendants() }
                continue
            }
            guard rv.isRegularFile == true else { continue }
            if u.lastPathComponent == ".DS_Store" { continue }
            let p = u.standardizedFileURL.path
            let size = Int64(rv.fileSize ?? 0)
            let mtime = rv.contentModificationDate?.timeIntervalSince1970 ?? 0
            idx[u.lastPathComponent, default: []].append((size, mtime, p))
            if p.hasPrefix(rootPath + "/") {
                let comps = String(p.dropFirst(rootPath.count + 1)).split(separator: "/").map(String.init)
                if let name = comps.last, comps.count <= 12 {
                    entries.append(LibEntry(dirs: Array(comps.dropLast()), name: name, path: p))
                }
            }
        }
        return RichScanResult(index: idx, entries: entries)
    }

    private nonisolated static func fileStat(_ path: String) -> (mtime: TimeInterval?, size: Int64?) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return (nil, nil) }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
        let size = (attrs[.size] as? NSNumber)?.int64Value
        return (mtime, size)
    }

    private nonisolated static func pickFromIndex(
        _ index: [String: [(size: Int64, mtime: TimeInterval, path: String)]],
        name: String,
        consumed: Set<String>
    ) -> (size: Int64, mtime: TimeInterval, path: String)? {
        guard let hits = index[name] else { return nil }
        return hits.first { !consumed.contains($0.path) }
    }

    private nonisolated static func skipKind(name: String, size: Int64, skipVideos: Bool, skipBig: Bool, bigLimit: Int64) -> SkipKind? {
        if skipVideos, isVideoFile(name) { return .video }
        if skipBig, size >= bigLimit { return .big }
        return nil
    }

    private nonisolated static func uniqueDestURL(dir: URL, fileId: Int64, name: String) -> URL {
        let clean = sanitizeName(name)
        let dest = dir.appendingPathComponent(clean)
        if FileManager.default.fileExists(atPath: dest.path) {
            return dir.appendingPathComponent("[\(fileId)] " + clean)
        }
        return dest
    }

    private nonisolated static func weblocPath(name: String, fileId: Int64, dir: URL) -> URL {
        let clean = sanitizeName(name.isEmpty ? "file-\(fileId)" : name)
        return dir.appendingPathComponent(clean + ".webloc")
    }

    @discardableResult
    private nonisolated static func writeWebloc(name: String, fileId: Int64, courseId: Int64, dir: URL) -> URL {
        let dest = weblocPath(name: name, fileId: fileId, dir: dir)
        guard !FileManager.default.fileExists(atPath: dest.path) else { return dest }
        let link = "\(Cfg.origin)/courses/\(courseId)/files/\(fileId)"
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: ["URL": link], format: .xml, options: 0)
            try data.write(to: dest, options: .atomic)
        } catch {
            log("webloc 写入失败 \(dest.lastPathComponent): \(error.localizedDescription)")
        }
        return dest
    }
}

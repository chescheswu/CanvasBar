import AppKit
import Foundation

// MARK: - 基础数据模型

public enum SkipKind: Sendable {
    case video, big
}

public struct SkippedFile: Error, Sendable {
    public let kind: SkipKind
    public let name: String
    public let size: Int64
    public init(kind: SkipKind, name: String, size: Int64) {
        self.kind = kind
        self.name = name
        self.size = size
    }
}

public struct LibEntry: Sendable {
    public let dirs: [String]
    public let name: String
    public let path: String
    public init(dirs: [String], name: String, path: String) {
        self.dirs = dirs
        self.name = name
        self.path = path
    }
}

public struct MenuNode: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let path: String?
    public let fid: String?
    public let isDir: Bool
    public let children: [MenuNode]
    public init(id: String, name: String, path: String?, fid: String?, isDir: Bool, children: [MenuNode]) {
        self.id = id
        self.name = name
        self.path = path
        self.fid = fid
        self.isDir = isDir
        self.children = children
    }
}

public struct CachedCourse: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let name: String
    public let folder: String
    public var url: URL { syncRoot.appendingPathComponent(folder, isDirectory: true) }
    public init(id: Int64, name: String, folder: String) {
        self.id = id
        self.name = name
        self.folder = folder
    }
}

public struct ManFile: Codable, Equatable, Sendable {
    public var name: String
    public var size: Int64
    public var path: String
    public var remoteUpdatedAt: String?
    public var localMtime: TimeInterval?
    public var localSize: Int64?

    public init(
        name: String,
        size: Int64,
        path: String,
        remoteUpdatedAt: String? = nil,
        localMtime: TimeInterval? = nil,
        localSize: Int64? = nil
    ) {
        self.name = name
        self.size = size
        self.path = path
        self.remoteUpdatedAt = remoteUpdatedAt
        self.localMtime = localMtime
        self.localSize = localSize
    }
}

public typealias Manifest = [String: [String: ManFile]]

public struct ExternalLink: Codable, Identifiable, Hashable, Sendable {
    public let title: String
    public let url: String
    public var id: String { url }
    public init(title: String, url: String) {
        self.title = title
        self.url = url
    }
}

public typealias LinkMap = [String: [ExternalLink]]

public struct SyncState: Codable, Sendable {
    public var lastSync: Date?
    public var upcoming: [UpcomingEvent]?
    public var skipVideos: Bool?
    public var skipBig: Bool?
    public var ddlDone: [String]?
    public var newFiles: [String: [String]]?
    public var syncDisabled: [Int64]?
    public var manual: [ManualDdl]?
    public var notifiedDdlKeys: [String]?
    public var lastUpdateCheck: Date?
    public var latestKnownVersion: String?

    public init(
        lastSync: Date? = nil,
        upcoming: [UpcomingEvent]? = nil,
        skipVideos: Bool? = nil,
        skipBig: Bool? = nil,
        ddlDone: [String]? = nil,
        newFiles: [String: [String]]? = nil,
        syncDisabled: [Int64]? = nil,
        manual: [ManualDdl]? = nil,
        notifiedDdlKeys: [String]? = nil,
        lastUpdateCheck: Date? = nil,
        latestKnownVersion: String? = nil
    ) {
        self.lastSync = lastSync
        self.upcoming = upcoming
        self.skipVideos = skipVideos
        self.skipBig = skipBig
        self.ddlDone = ddlDone
        self.newFiles = newFiles
        self.syncDisabled = syncDisabled
        self.manual = manual
        self.notifiedDdlKeys = notifiedDdlKeys
        self.lastUpdateCheck = lastUpdateCheck
        self.latestKnownVersion = latestKnownVersion
    }
}

public struct UpcomingEvent: Codable, Identifiable, Hashable, Sendable {
    public let title: String
    public let due: String
    public let context: String
    public var evid: String?
    public var url: String?
    public var submitted: Bool?
    public var ptype: String?

    public init(
        title: String,
        due: String,
        context: String,
        evid: String? = nil,
        url: String? = nil,
        submitted: Bool? = nil,
        ptype: String? = nil
    ) {
        self.title = title
        self.due = due
        self.context = context
        self.evid = evid
        self.url = url
        self.submitted = submitted
        self.ptype = ptype
    }

    public var id: String {
        if let e = evid, !e.isEmpty { return e }
        return title + "|" + due
    }

    public var dueDate: Date? { DateFmt.parseISO(due) }

    public var daysLeft: Int? {
        guard let d = dueDate else { return nil }
        let cal = Calendar.current
        return cal.dateComponents([.day],
                                  from: cal.startOfDay(for: Date()),
                                  to: cal.startOfDay(for: d)).day
    }

    public var dueText: String {
        guard let d = dueDate else { return due }
        return DateFmt.formatFullDue(d)
    }

    public var shortDueText: String {
        guard let d = dueDate else { return due }
        return DateFmt.formatShortDue(d)
    }
}

public struct ManualDdl: Codable, Identifiable, Hashable, Sendable {
    public var uid: String = UUID().uuidString
    public var title: String
    public var courseId: Int64
    public var due: String
    public var id: String { uid }

    public init(uid: String = UUID().uuidString, title: String, courseId: Int64, due: String) {
        self.uid = uid
        self.title = title
        self.courseId = courseId
        self.due = due
    }

    public var event: UpcomingEvent {
        UpcomingEvent(title: title, due: due,
                      context: courseId == 0 ? "" : String(courseId),
                      evid: "manual-\(uid)", url: nil, submitted: false, ptype: "manual")
    }
}

public enum AuthHealth: Equatable, Sendable {
    case unknown
    case connected
    case expired
    case tokenMode
}

// MARK: - 六源发现与自动分类

public enum FileSourceKind: Int, Comparable, Sendable {
    case module = 1
    case assignment = 2
    case announcement = 3
    case syllabus = 4
    case page = 5
    case files = 6

    public static func < (lhs: FileSourceKind, rhs: FileSourceKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct DiscoveredFile: Sendable {
    public let id: Int64
    public var name: String?
    public var source: FileSourceKind
    public var subpath: [String]
    public var remoteUpdatedAt: String?
    public var remoteSize: Int64?
    public var directURL: String?
    public var referencedOutsideFiles: Bool

    public init(
        id: Int64,
        name: String? = nil,
        source: FileSourceKind,
        subpath: [String] = [],
        remoteUpdatedAt: String? = nil,
        remoteSize: Int64? = nil,
        directURL: String? = nil,
        referencedOutsideFiles: Bool = true
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.subpath = subpath
        self.remoteUpdatedAt = remoteUpdatedAt
        self.remoteSize = remoteSize
        self.directURL = directURL
        self.referencedOutsideFiles = referencedOutsideFiles
    }
}

public enum Categorizer {
    /// 按文件 id 合并六源结果：优先保留语义更高（rawValue 更小）来源的子目录，同时聚合元数据
    public static func mergeDiscovered(_ items: [DiscoveredFile]) -> [DiscoveredFile] {
        var map: [Int64: DiscoveredFile] = [:]
        for item in items {
            if var existing = map[item.id] {
                if item.source < existing.source && !item.subpath.isEmpty {
                    existing.source = item.source
                    existing.subpath = item.subpath
                } else if existing.subpath.isEmpty && !item.subpath.isEmpty {
                    existing.source = min(existing.source, item.source)
                    existing.subpath = item.subpath
                }
                if (existing.name ?? "").isEmpty, let n = item.name, !n.isEmpty {
                    existing.name = n
                }
                if existing.remoteUpdatedAt == nil, let u = item.remoteUpdatedAt {
                    existing.remoteUpdatedAt = u
                }
                if (existing.remoteSize ?? 0) <= 0, let s = item.remoteSize, s > 0 {
                    existing.remoteSize = s
                }
                if existing.directURL == nil, let d = item.directURL {
                    existing.directURL = d
                }
                existing.referencedOutsideFiles = existing.referencedOutsideFiles || item.referencedOutsideFiles
                map[item.id] = existing
            } else {
                map[item.id] = item
            }
        }
        return map.values.sorted { $0.id < $1.id }
    }

    /// 清洗相对路径段（过滤空段、`.`、`..`）并计算目标目录
    public static func sanitizedComponents(_ raw: [String]) -> [String] {
        raw.compactMap { seg in
            let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "." || trimmed == ".." { return nil }
            let clean = sanitizeName(trimmed)
            return clean.isEmpty ? nil : clean
        }
    }

    public static func targetDirectory(courseRoot: URL, subpath: [String], autoCategorize: Bool) -> URL {
        guard autoCategorize else { return courseRoot }
        let comps = sanitizedComponents(subpath)
        guard !comps.isEmpty else { return courseRoot }
        return comps.reduce(courseRoot) { $0.appendingPathComponent($1, isDirectory: true) }
    }
}

// MARK: - 智能护笔记更新策略

public enum UpdatePolicy {
    public enum Decision: Equatable, Sendable {
        case keepExisting(backfillMeta: Bool)
        case overwriteInPlace
        case saveVersionedCopy(fileName: String)
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()

    public static func versionedFileName(_ original: String, date: Date = Date()) -> String {
        let tag = dateFmt.string(from: date)
        let ns = original as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        if ext.isEmpty {
            return "\(base) (新版 \(tag))"
        }
        return "\(base) (新版 \(tag)).\(ext)"
    }

    public static func decide(
        manifestEntry: ManFile,
        remoteUpdatedAt: String?,
        remoteSize: Int64?,
        currentLocalMtime: TimeInterval?,
        currentLocalSize: Int64?,
        now: Date = Date()
    ) -> Decision {
        // v2.15 历史记录迁移：首次补全元数据，绝不重下或覆盖
        guard let prevUpdated = manifestEntry.remoteUpdatedAt, !prevUpdated.isEmpty else {
            return .keepExisting(backfillMeta: true)
        }
        guard let curUpdated = remoteUpdatedAt, !curUpdated.isEmpty else {
            return .keepExisting(backfillMeta: false)
        }
        if curUpdated == prevUpdated {
            if let rs = remoteSize, rs > 0, manifestEntry.size > 0, rs != manifestEntry.size {
                // 时间戳相同但大小明确变化，仍按更新处理
            } else {
                return .keepExisting(backfillMeta: false)
            }
        }

        // 远端确有更新：判断本地是否曾被用户修改/批注
        if let recordedMtime = manifestEntry.localMtime,
           let recordedSize = manifestEntry.localSize,
           let curMtime = currentLocalMtime,
           let curSize = currentLocalSize,
           abs(curMtime - recordedMtime) <= 2.0,
           curSize == recordedSize {
            return .overwriteInPlace
        }

        return .saveVersionedCopy(fileName: versionedFileName(manifestEntry.name, date: now))
    }
}

// MARK: - HTML 链接与文件 ID 提取

public enum LinkExtractor {
    public static func unescapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    public static func extractFileIDs(from html: String, anchorOnly: Bool) -> [Int64] {
        let pattern = anchorOnly
            ? #"<a\b[^>]*href\s*=\s*["'][^"']*\/files\/(\d+)[^"']*["'][^>]*>"#
            : #"\/files\/(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var out: [Int64] = []
        var seen = Set<Int64>()
        for m in matches where m.numberOfRanges >= 2 {
            let sub = ns.substring(with: m.range(at: 1))
            if let fid = Int64(sub), !seen.contains(fid) {
                seen.insert(fid)
                out.append(fid)
            }
        }
        return out
    }

    public static func extractExternalLinks(from html: String, canvasHost: String) -> [ExternalLink] {
        let pattern = #"<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>([\s\S]*?)<\/a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var out: [ExternalLink] = []
        var seenURLs = Set<String>()
        let hostLower = canvasHost.lowercased()

        for m in matches where m.numberOfRanges >= 3 {
            let rawHref = unescapeHTML(ns.substring(with: m.range(at: 1))).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawInner = ns.substring(with: m.range(at: 2))
            if let link = normalizeExternalLink(url: rawHref, rawTitle: rawInner, canvasHost: hostLower, seen: &seenURLs) {
                out.append(link)
            }
        }
        return out
    }

    public static func normalizeExternalLink(
        url rawURL: String,
        rawTitle: String,
        canvasHost: String,
        seen: inout Set<String>
    ) -> ExternalLink? {
        let urlStr = unescapeHTML(rawURL).trimmingCharacters(in: .whitespacesAndNewlines)
        guard urlStr.lowercased().hasPrefix("http://") || urlStr.lowercased().hasPrefix("https://"),
              let u = URL(string: urlStr),
              let h = u.host?.lowercased(), !h.isEmpty else { return nil }
        if !canvasHost.isEmpty && (h.contains(canvasHost) || h.contains("instructure.com")) {
            return nil
        }

        // 去重用标准化 key（去尾部斜杠）
        var normKey = urlStr
        while normKey.hasSuffix("/") && normKey.count > 8 { normKey.removeLast() }
        guard !seen.contains(normKey) else { return nil }
        seen.insert(normKey)

        var title = unescapeHTML(rawTitle)
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s*Links?\s+to\s+an\s+external\s+site\.?"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if title.count < 3 {
            let cleanHost = h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
            let path = u.path.count > 1 ? String(u.path.prefix(36)) : ""
            title = cleanHost + path
        }
        if title.count > 60 {
            title = String(title.prefix(58)) + "…"
        }
        return ExternalLink(title: title, url: urlStr)
    }
}

// MARK: - Cookie 匹配 & 版本比较

public enum CookieMatcher {
    public static func matching(cookies: [HTTPCookie], forHost host: String, now: Date = Date()) -> [HTTPCookie] {
        let h = host.lowercased()
        return cookies.filter { c in
            if let exp = c.expiresDate, exp <= now { return false }
            var d = c.domain.lowercased()
            while d.hasPrefix(".") { d.removeFirst() }
            return !d.isEmpty && (h == d || h.hasSuffix("." + d))
        }
    }

    public static func isSessionCookie(_ cookie: HTTPCookie) -> Bool {
        cookie.name.lowercased().contains("session")
    }

    public static func signature(cookies: [HTTPCookie], forHost host: String) -> String {
        matching(cookies: cookies, forHost: host)
            .map { "\($0.name)=\($0.value)" }
            .sorted()
            .joined(separator: ";")
    }
}

public enum VersionCompare {
    public static func versionTuple(_ s: String) -> [Int] {
        s.trimmingCharacters(in: CharacterSet(charactersIn: " vV"))
            .split(separator: ".")
            .map { Int(String($0.prefix(while: { $0.isNumber }))) ?? 0 }
    }

    public static func isNewer(_ remote: String, than local: String) -> Bool {
        let a = versionTuple(remote), b = versionTuple(local)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

// MARK: - 菜单尺寸

public enum MenuMetrics {
    public static let textWidth: CGFloat = 223
    public static let font = NSFont.menuFont(ofSize: 0)

    public static func width(_ s: String) -> CGFloat {
        (s as NSString).size(withAttributes: [.font: font]).width
    }

    public static func fit(_ s: String) -> String {
        guard width(s) > textWidth else { return s }
        let chars = Array(s)
        var lo = 1, hi = max(1, chars.count - 1)
        var best = "…"
        while lo <= hi {
            let keep = (lo + hi) / 2
            let head = max(1, Int((Double(keep) * 0.6).rounded()))
            let tail = max(0, keep - head)
            let cand = String(chars.prefix(head)) + "…" + (tail > 0 ? String(chars.suffix(tail)) : "")
            if width(cand) <= textWidth {
                best = cand
                lo = keep + 1
            } else {
                hi = keep - 1
            }
        }
        return best
    }

    public static func wrap(_ s: String) -> [String] {
        let t = s.replacingOccurrences(of: "🆕 ", with: "🆕\u{00A0}")
        guard width(t) > textWidth else { return [t] }
        var lines: [String] = []
        var line = ""
        for w in t.split(whereSeparator: { $0 == " " || $0 == "　" }) {
            let word = String(w)
            let cand = line.isEmpty ? word : line + " " + word
            if width(cand) <= textWidth {
                line = cand
                continue
            }
            if !line.isEmpty {
                lines.append(line)
                line = ""
            }
            if width(word) <= textWidth {
                line = word
                continue
            }
            var chunk = ""
            for ch in word {
                if width(chunk + String(ch)) <= textWidth {
                    chunk.append(ch)
                } else {
                    lines.append(chunk)
                    chunk = String(ch)
                }
            }
            line = chunk
        }
        if !line.isEmpty { lines.append(line) }
        return lines.isEmpty ? [t] : lines
    }

    public static func truncated(_ s: String) -> Bool { width(s) > textWidth }
}

import Foundation

// MARK: - 原生 URLSession Canvas 客户端（零 WebKit）

public enum CanvasAPIError: LocalizedError, Sendable {
    case needLogin
    case notFoundOrForbidden(Int)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .needLogin: return "Canvas 会话失效，需要重新登录"
        case .notFoundOrForbidden(let code): return "Canvas 资源不可访问（HTTP \(code)）"
        case .badResponse(let msg): return "Canvas 响应异常：\(msg)"
        }
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class SafeDownloadRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let canvasHost: String
    init(canvasHost: String) {
        self.canvasHost = canvasHost.lowercased()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var req = request
        let targetHost = (req.url?.host ?? "").lowercased()
        if !canvasHost.isEmpty && !targetHost.contains(canvasHost) {
            req.setValue(nil, forHTTPHeaderField: "Cookie")
            req.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(req)
    }
}

public final class CanvasClient: @unchecked Sendable {
    public static let shared = CanvasClient()

    private let noRedirectDelegate = NoRedirectDelegate()
    private lazy var apiSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg, delegate: noRedirectDelegate, delegateQueue: nil)
    }()

    private func makeDownloadSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 300
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg, delegate: SafeDownloadRedirectDelegate(canvasHost: Cfg.host), delegateQueue: nil)
    }

    private init() {}

    // MARK: 请求构造与响应 Cookie 持久化

    private func makeRequest(url: URL, acceptJSON: Bool = true) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        if acceptJSON {
            req.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if Cfg.useApiToken, let token = TokenVault.get(), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else {
            let cookies = CookieMatcher.matching(cookies: CookieVault.loadCookies(), forHost: Cfg.host)
            for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        return req
    }

    private func captureResponseCookies(_ http: HTTPURLResponse, url: URL) {
        guard !Cfg.useApiToken else { return }
        let headers = Dictionary(uniqueKeysWithValues: http.allHeaderFields.compactMap { k, v -> (String, String)? in
            guard let ks = k as? String, let vs = v as? String else { return nil }
            return (ks, vs)
        })
        let newCookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        if !newCookies.isEmpty {
            CookieVault.mergeResponseCookies(newCookies)
        }
    }

    private func apiURL(for pathOrURL: String) throws -> URL {
        if pathOrURL.lowercased().hasPrefix("http://") || pathOrURL.lowercased().hasPrefix("https://") {
            guard let u = URL(string: pathOrURL) else {
                throw CanvasAPIError.badResponse("无效 URL: \(pathOrURL)")
            }
            return u
        }
        let base = Cfg.origin
        let sep = pathOrURL.hasPrefix("/") ? "" : "/"
        guard let u = URL(string: base + sep + pathOrURL) else {
            throw CanvasAPIError.badResponse("无效路径: \(pathOrURL)")
        }
        return u
    }

    private func getData(_ pathOrURL: String) async throws -> (Data, HTTPURLResponse) {
        let url = try apiURL(for: pathOrURL)
        let req = makeRequest(url: url)
        let (data, resp) = try await apiSession.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw CanvasAPIError.badResponse("非 HTTP 响应")
        }
        if (300...399).contains(http.statusCode) {
            throw CanvasAPIError.needLogin
        }
        if http.statusCode == 401 {
            throw CanvasAPIError.needLogin
        }
        if http.statusCode == 403 || http.statusCode == 404 {
            throw CanvasAPIError.notFoundOrForbidden(http.statusCode)
        }
        guard (200...299).contains(http.statusCode) else {
            throw CanvasAPIError.badResponse("HTTP \(http.statusCode) \(url.path)")
        }
        captureResponseCookies(http, url: url)
        return (data, http)
    }

    public static func parseNextLink(from response: HTTPURLResponse, allowedHost: String) -> URL? {
        let linkHeader = response.value(forHTTPHeaderField: "Link") ?? ""
        guard !linkHeader.isEmpty else { return nil }
        for part in linkHeader.split(separator: ",") {
            let s = String(part)
            guard s.contains("rel=\"next\"") || s.contains("rel='next'") else { continue }
            guard let start = s.firstIndex(of: "<"), let end = s.firstIndex(of: ">"), start < end else { continue }
            let raw = String(s[s.index(after: start)..<end])
            if let u = URL(string: raw),
               let h = u.host?.lowercased(),
               allowedHost.isEmpty || h.contains(allowedHost.lowercased()) {
                return u
            }
        }
        return nil
    }

    private func fetchAllPages<T: Decodable>(_ path: String, as type: T.Type = T.self) async throws -> [T] {
        var out: [T] = []
        var nextURL: String? = path
        var pageCount = 0
        while let current = nextURL, pageCount < 50 {
            pageCount += 1
            let (data, http) = try await getData(current)
            let items = try JSONDecoder().decode([T].self, from: data)
            out.append(contentsOf: items)
            nextURL = Self.parseNextLink(from: http, allowedHost: Cfg.host)?.absoluteString
        }
        return out
    }

    // MARK: 会话验证 & Token 测试

    public func verifySelf() async -> Bool {
        if Cfg.useApiToken {
            guard let t = TokenVault.get(), !t.isEmpty else { return false }
        } else {
            let cookies = CookieMatcher.matching(cookies: CookieVault.loadCookies(), forHost: Cfg.host)
            guard !cookies.isEmpty else { return false }
        }
        do {
            _ = try await getData("/api/v1/users/self")
            return true
        } catch {
            return false
        }
    }

    public func testToken(_ token: String, origin: String) async -> (ok: Bool, userName: String?, error: String?) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, nil, "Token 不能为空") }
        var base = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.lowercased().hasPrefix("http") { base = "https://" + base }
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/api/v1/users/self") else {
            return (false, nil, "Canvas 域名无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")

        do {
            let (data, resp) = try await apiSession.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return (false, nil, "非 HTTP 响应")
            }
            guard http.statusCode == 200 else {
                return (false, nil, "HTTP \(http.statusCode)（Token 无效或已过期）")
            }
            struct UserInfo: Decodable { let name: String?; let short_name: String? }
            let info = try? JSONDecoder().decode(UserInfo.self, from: data)
            return (true, info?.short_name ?? info?.name, nil)
        } catch {
            return (false, nil, error.localizedDescription)
        }
    }

    // MARK: 课程与 DDL

    private struct APICourse: Decodable {
        let id: Int64
        let name: String?
        let syllabus_body: String?
    }

    public func fetchCourses() async throws -> [(Int64, String)] {
        let list: [APICourse] = try await fetchAllPages("/api/v1/courses?enrollment_state=active&per_page=100")
        return list.compactMap { c in c.name.map { (c.id, $0) } }
    }

    private struct APIPlannerItem: Decodable {
        let course_id: Int64?
        let plannable_id: Int64?
        let plannable_type: String?
        let plannable: Plannable?
        let submissions: SubmissionStatus?

        struct Plannable: Decodable {
            let title: String?
            let name: String?
            let due_at: String?
            let html_url: String?
        }

        // Canvas planner/items 的 submissions 可能是 Bool、Dict 或 Array
        enum SubmissionStatus: Decodable {
            case submitted(Bool)
            case list([Sub])
            struct Sub: Decodable { let submitted: Bool? }

            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let b = try? c.decode(Bool.self) {
                    self = .submitted(b)
                } else if let arr = try? c.decode([Sub].self) {
                    self = .list(arr)
                } else if let one = try? c.decode(Sub.self) {
                    self = .list([one])
                } else {
                    self = .submitted(false)
                }
            }

            var isSubmitted: Bool {
                switch self {
                case .submitted(let b): return b
                case .list(let arr): return arr.contains { $0.submitted == true }
                }
            }
        }
    }

    private struct APIUpcomingEvent: Decodable {
        let title: String?
        let due_at: String?
        let html_url: String?
        let context_code: String?
        let assignment: AssignmentInfo?
        struct AssignmentInfo: Decodable {
            let id: Int64?
            let due_at: String?
            let html_url: String?
        }
    }

    public func fetchUpcoming() async throws -> [UpcomingEvent] {
        var out: [UpcomingEvent] = []
        var src = "none"

        if let items: [APIPlannerItem] = try? await fetchAllPages("/api/v1/planner/items?per_page=100") {
            for it in items {
                if it.plannable_type == "calendar_event" { continue }
                guard let due = it.plannable?.due_at, !due.isEmpty else { continue }
                let evid = it.plannable_id.map(String.init) ?? ""
                let title = it.plannable?.title ?? it.plannable?.name ?? it.plannable_type ?? "(untitled)"
                let cid = it.course_id.map(String.init) ?? ""
                let sub = it.submissions?.isSubmitted ?? false
                out.append(UpcomingEvent(
                    title: title,
                    due: due,
                    context: cid,
                    evid: evid,
                    url: it.plannable?.html_url ?? "",
                    submitted: sub,
                    ptype: it.plannable_type ?? ""
                ))
            }
            if !out.isEmpty { src = "planner(\(items.count))" }
        }

        if out.isEmpty {
            let items: [APIUpcomingEvent] = try await fetchAllPages("/api/v1/users/self/upcoming_events?per_page=50")
            for it in items {
                guard let due = it.assignment?.due_at ?? it.due_at, !due.isEmpty else { continue }
                let ctx = (it.context_code ?? "").replacingOccurrences(of: "course_", with: "")
                let evid = it.assignment?.id.map(String.init) ?? ""
                out.append(UpcomingEvent(
                    title: it.title ?? "(untitled)",
                    due: due,
                    context: ctx,
                    evid: evid,
                    url: it.html_url ?? it.assignment?.html_url ?? "",
                    submitted: false,
                    ptype: "assignment"
                ))
            }
            src = "upcoming(\(items.count))"
        }

        let cutoff = Date().addingTimeInterval(-86400)
        var filtered = out.filter { ($0.dueDate ?? .distantPast) > cutoff }
        filtered.sort { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
        if filtered.count > 20 { filtered = Array(filtered.prefix(20)) }
        for i in filtered.indices where (filtered[i].url ?? "").isEmpty {
            filtered[i].url = ddlFallbackURL(filtered[i])
        }
        log("DDL 来源: \(src)，有效 \(filtered.count) 条")
        return filtered
    }

    private func ddlFallbackURL(_ e: UpcomingEvent) -> String? {
        guard let pid = e.evid, !pid.isEmpty, !e.context.isEmpty else { return nil }
        switch e.ptype ?? "" {
        case "assignment": return "\(Cfg.origin)/courses/\(e.context)/assignments/\(pid)"
        case "quiz": return "\(Cfg.origin)/courses/\(e.context)/quizzes/\(pid)"
        case "discussion_topic": return "\(Cfg.origin)/courses/\(e.context)/discussion_topics/\(pid)"
        default: return "\(Cfg.origin)/courses/\(e.context)"
        }
    }

    // MARK: 六源并发抓取

    private struct APIModule: Decodable {
        let name: String?
        let items: [Item]?
        struct Item: Decodable {
            let type: String?
            let content_id: Int64?
            let title: String?
            let external_url: String?
        }
    }

    private struct APIAnnouncement: Decodable {
        let message: String?
        let attachments: [Attachment]?
        struct Attachment: Decodable {
            let id: Int64?
            let display_name: String?
            let filename: String?
        }
    }

    private struct APIPageSummary: Decodable {
        let url: String?
    }

    private struct APIPageDetail: Decodable {
        let body: String?
    }

    private struct APIFolder: Decodable {
        let id: Int64
        let full_name: String?
    }

    private struct APIFile: Decodable {
        let id: Int64
        let folder_id: Int64?
        let display_name: String?
        let filename: String?
        let size: Int64?
        let url: String?
        let updated_at: String?
        let hidden: Bool?
        let locked_for_user: Bool?
    }

    private struct APIAssignment: Decodable {
        let name: String?
        let description: String?
    }

    private struct APIPublicURL: Decodable {
        let public_url: String?
        let url: String?
        let display_name: String?
        let size: Int64?
        var link: String? { public_url ?? url }
    }

    private struct SourceResult: Sendable {
        var files: [DiscoveredFile] = []
        var links: [ExternalLink] = []
        var error: String? = nil
        var statLabel: String = ""
    }

    public func fetchCourseContent(courseId: Int64) async -> (files: [DiscoveredFile], links: [ExternalLink], allSourcesOK: Bool) {
        let host = Cfg.host
        let results: [SourceResult] = await withTaskGroup(of: SourceResult.self) { group in
            group.addTask { await self.fetchModulesSource(courseId: courseId, canvasHost: host) }
            group.addTask { await self.fetchAnnouncementsSource(courseId: courseId, canvasHost: host) }
            group.addTask { await self.fetchPagesSource(courseId: courseId, canvasHost: host) }
            group.addTask { await self.fetchFilesSource(courseId: courseId) }
            group.addTask { await self.fetchAssignmentsSource(courseId: courseId, canvasHost: host) }
            group.addTask { await self.fetchSyllabusSource(courseId: courseId, canvasHost: host) }

            var arr: [SourceResult] = []
            for await r in group { arr.append(r) }
            return arr
        }

        var allFiles: [DiscoveredFile] = []
        var allLinks: [ExternalLink] = []
        var seenLinkURLs = Set<String>()
        var errors: [String] = []
        var stats: [String] = []

        for r in results {
            allFiles.append(contentsOf: r.files)
            for l in r.links {
                var norm = l.url
                while norm.hasSuffix("/") && norm.count > 8 { norm.removeLast() }
                if !seenLinkURLs.contains(norm) {
                    seenLinkURLs.insert(norm)
                    allLinks.append(l)
                }
            }
            if let e = r.error { errors.append(e) }
            if !r.statLabel.isEmpty { stats.append(r.statLabel) }
        }

        var merged = Categorizer.mergeDiscovered(allFiles)
        if Cfg.filterFilesSmallImages {
            merged = merged.filter { f in
                if f.referencedOutsideFiles { return true }
                return !shouldFilterFilesSmallImage(name: f.name ?? "", size: f.remoteSize ?? 0)
            }
        }

        log("  六源统计(\(courseId)): \(stats.joined(separator: " "))")
        if !errors.isEmpty {
            log("  ⚠️ 源请求异常 course=\(courseId): \(errors.joined(separator: "; "))")
        }
        return (merged, Array(allLinks.prefix(25)), errors.isEmpty)
    }

    private func fetchModulesSource(courseId: Int64, canvasHost: String) async -> SourceResult {
        var res = SourceResult()
        do {
            let mods: [APIModule] = try await fetchAllPages("/api/v1/courses/\(courseId)/modules?include[]=items&per_page=100")
            var seen = Set<String>()
            for m in mods {
                let modName = sanitizeName((m.name ?? "Modules").trimmingCharacters(in: .whitespacesAndNewlines))
                let sub = modName.isEmpty ? ["Modules"] : [modName]
                for it in m.items ?? [] {
                    if it.type == "File", let cid = it.content_id {
                        res.files.append(DiscoveredFile(
                            id: cid,
                            name: it.title,
                            source: .module,
                            subpath: sub,
                            referencedOutsideFiles: true
                        ))
                    } else if it.type == "ExternalUrl", let ext = it.external_url,
                              let link = LinkExtractor.normalizeExternalLink(
                                url: ext,
                                rawTitle: it.title ?? "",
                                canvasHost: canvasHost.lowercased(),
                                seen: &seen
                              ) {
                        res.links.append(link)
                    }
                }
            }
            res.statLabel = "mods=\(mods.count)"
        } catch CanvasAPIError.notFoundOrForbidden {
            res.statLabel = "mods=0"
        } catch {
            res.error = "modules:\(error.localizedDescription)"
        }
        return res
    }

    private func fetchAnnouncementsSource(courseId: Int64, canvasHost: String) async -> SourceResult {
        var res = SourceResult()
        do {
            let anns: [APIAnnouncement] = try await fetchAllPages("/api/v1/courses/\(courseId)/discussion_topics?only_announcements=true&per_page=100")
            for a in anns {
                for at in a.attachments ?? [] {
                    if let aid = at.id {
                        res.files.append(DiscoveredFile(
                            id: aid,
                            name: at.display_name ?? at.filename,
                            source: .announcement,
                            subpath: ["Announcements"],
                            referencedOutsideFiles: true
                        ))
                    }
                }
                let msg = a.message ?? ""
                for fid in LinkExtractor.extractFileIDs(from: msg, anchorOnly: false) {
                    res.files.append(DiscoveredFile(
                        id: fid,
                        name: nil,
                        source: .announcement,
                        subpath: ["Announcements"],
                        referencedOutsideFiles: true
                    ))
                }
                res.links.append(contentsOf: LinkExtractor.extractExternalLinks(from: msg, canvasHost: canvasHost))
            }
            res.statLabel = "anns=\(anns.count)"
        } catch CanvasAPIError.notFoundOrForbidden {
            res.statLabel = "anns=0"
        } catch {
            res.error = "anns:\(error.localizedDescription)"
        }
        return res
    }

    private func fetchPagesSource(courseId: Int64, canvasHost: String) async -> SourceResult {
        var res = SourceResult()
        do {
            var bodies: [String] = []
            if let (fpData, _) = try? await getData("/api/v1/courses/\(courseId)/front_page"),
               let fp = try? JSONDecoder().decode(APIPageDetail.self, from: fpData),
               let body = fp.body {
                bodies.append(body)
            }
            let pages: [APIPageSummary] = try await fetchAllPages("/api/v1/courses/\(courseId)/pages?per_page=100")
            let slugs = pages.compactMap(\.url).filter { !$0.isEmpty }
            // 限流 6 并发获取页面正文
            var idx = 0
            while idx < slugs.count {
                let batch = Array(slugs[idx..<min(idx + 6, slugs.count)])
                idx += 6
                let batchBodies = await withTaskGroup(of: String?.self) { group in
                    for slug in batch {
                        group.addTask {
                            let enc = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
                            guard let (d, _) = try? await self.getData("/api/v1/courses/\(courseId)/pages/\(enc)"),
                                  let detail = try? JSONDecoder().decode(APIPageDetail.self, from: d) else { return nil }
                            return detail.body
                        }
                    }
                    var out: [String] = []
                    for await b in group {
                        if let b { out.append(b) }
                    }
                    return out
                }
                bodies.append(contentsOf: batchBodies)
            }

            for b in bodies {
                for fid in LinkExtractor.extractFileIDs(from: b, anchorOnly: true) {
                    res.files.append(DiscoveredFile(
                        id: fid,
                        name: nil,
                        source: .page,
                        subpath: ["Pages"],
                        referencedOutsideFiles: true
                    ))
                }
                res.links.append(contentsOf: LinkExtractor.extractExternalLinks(from: b, canvasHost: canvasHost))
            }
            res.statLabel = "pages=\(pages.count)/\(bodies.count)"
        } catch CanvasAPIError.notFoundOrForbidden {
            res.statLabel = "pages=0"
        } catch {
            res.error = "pages:\(error.localizedDescription)"
        }
        return res
    }

    private func fetchFilesSource(courseId: Int64) async -> SourceResult {
        var res = SourceResult()
        do {
            var folderMap: [Int64: [String]] = [:]
            if let folders: [APIFolder] = try? await fetchAllPages("/api/v1/courses/\(courseId)/folders?per_page=100") {
                for folder in folders {
                    var comps = (folder.full_name ?? "")
                        .split(separator: "/")
                        .map(String.init)
                    if let first = comps.first?.lowercased(), first == "course files" {
                        comps.removeFirst()
                    }
                    folderMap[folder.id] = Categorizer.sanitizedComponents(comps)
                }
            }
            let files: [APIFile] = try await fetchAllPages("/api/v1/courses/\(courseId)/files?per_page=100")
            for f in files {
                if f.hidden == true || f.locked_for_user == true { continue }
                let sub = f.folder_id.flatMap { folderMap[$0] } ?? []
                res.files.append(DiscoveredFile(
                    id: f.id,
                    name: f.display_name ?? f.filename,
                    source: .files,
                    subpath: sub,
                    remoteUpdatedAt: f.updated_at,
                    remoteSize: f.size,
                    directURL: f.url,
                    referencedOutsideFiles: false
                ))
            }
            res.statLabel = "files=\(files.count)"
        } catch CanvasAPIError.notFoundOrForbidden {
            res.statLabel = "files=0"
        } catch {
            res.error = "files:\(error.localizedDescription)"
        }
        return res
    }

    private func fetchAssignmentsSource(courseId: Int64, canvasHost: String) async -> SourceResult {
        var res = SourceResult()
        do {
            let items: [APIAssignment] = try await fetchAllPages("/api/v1/courses/\(courseId)/assignments?per_page=100")
            for a in items {
                let desc = a.description ?? ""
                guard !desc.isEmpty else { continue }
                for fid in LinkExtractor.extractFileIDs(from: desc, anchorOnly: true) {
                    res.files.append(DiscoveredFile(
                        id: fid,
                        name: nil,
                        source: .assignment,
                        subpath: ["Assignments"],
                        referencedOutsideFiles: true
                    ))
                }
                res.links.append(contentsOf: LinkExtractor.extractExternalLinks(from: desc, canvasHost: canvasHost))
            }
            res.statLabel = "assign=\(items.count)"
        } catch CanvasAPIError.notFoundOrForbidden {
            res.statLabel = "assign=0"
        } catch {
            res.error = "assignments:\(error.localizedDescription)"
        }
        return res
    }

    private func fetchSyllabusSource(courseId: Int64, canvasHost: String) async -> SourceResult {
        var res = SourceResult()
        do {
            let (data, _) = try await getData("/api/v1/courses/\(courseId)?include[]=syllabus_body")
            let course = try JSONDecoder().decode(APICourse.self, from: data)
            let body = course.syllabus_body ?? ""
            if !body.isEmpty {
                for fid in LinkExtractor.extractFileIDs(from: body, anchorOnly: true) {
                    res.files.append(DiscoveredFile(
                        id: fid,
                        name: nil,
                        source: .syllabus,
                        subpath: ["Syllabus"],
                        referencedOutsideFiles: true
                    ))
                }
                res.links.append(contentsOf: LinkExtractor.extractExternalLinks(from: body, canvasHost: canvasHost))
            }
            res.statLabel = "syl=\(body.isEmpty ? 0 : 1)"
        } catch CanvasAPIError.notFoundOrForbidden {
            res.statLabel = "syl=0"
        } catch {
            res.error = "syllabus:\(error.localizedDescription)"
        }
        return res
    }

    // MARK: 文件元数据解析与下载

    public func resolveFileMeta(fileId: Int64) async -> (name: String?, link: String?, size: Int64?, updatedAt: String?) {
        // 优先走 /api/v1/files/:id（包含 updated_at、size、url、display_name）
        if let (data, _) = try? await getData("/api/v1/files/\(fileId)"),
           let meta = try? JSONDecoder().decode(APIFile.self, from: data) {
            let rawName = meta.display_name ?? meta.filename ?? nameFromURL(meta.url ?? "")
            if let link = meta.url, !link.isEmpty {
                return (rawName, link, meta.size, meta.updated_at)
            }
            // 无 url 时补查 public_url，同时保留 updated_at / size
            if let (puData, _) = try? await getData("/api/v1/files/\(fileId)/public_url"),
               let pu = try? JSONDecoder().decode(APIPublicURL.self, from: puData),
               let link = pu.link {
                return (rawName ?? pu.display_name ?? nameFromURL(link), link, meta.size ?? pu.size, meta.updated_at)
            }
        }
        // 回退 public_url
        if let (puData, _) = try? await getData("/api/v1/files/\(fileId)/public_url"),
           let pu = try? JSONDecoder().decode(APIPublicURL.self, from: puData),
           let link = pu.link {
            return (pu.display_name ?? nameFromURL(link), link, pu.size, nil)
        }
        return (nil, nil, nil, nil)
    }

    public func downloadFile(url: URL, to destURL: URL) async throws -> URL {
        let req = makeRequest(url: url, acceptJSON: false)
        let session = makeDownloadSession()
        defer { session.finishTasksAndInvalidate() }
        let (tmp, resp) = try await session.download(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(code) else {
            try? FileManager.default.removeItem(at: tmp)
            throw CanvasAPIError.badResponse("下载失败 HTTP \(code)")
        }
        let dir = destURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destURL)
        try FileManager.default.moveItem(at: tmp, to: destURL)
        return destURL
    }

    public func nameFromURL(_ link: String) -> String? {
        guard let u = URL(string: link) else { return nil }
        let last = u.lastPathComponent
        let decoded = last.removingPercentEncoding ?? last
        return decoded.isEmpty ? nil : decoded
    }
}

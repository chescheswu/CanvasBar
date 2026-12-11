import Foundation
import Security

// MARK: - 登录凭据（Keychain）

public struct VaultCredential: Sendable {
    public let user: String
    public let password: String
    public init(user: String, password: String) {
        self.user = user
        self.password = password
    }
}

public enum LoginVault {
    private static let service = "local.chester.canvasbar.canvas"

    private static var cache: VaultCredential?
    private static var didAttempt = false
    private static var loading = false
    private static var waiters: [(VaultCredential?) -> Void] = []
    private static var missingNoticeShown = false

    public static func load(_ done: @escaping (VaultCredential?) -> Void) {
        if !Thread.isMainThread { DispatchQueue.main.async { load(done) }; return }
        if let c = cache { done(c); return }
        if didAttempt { done(nil); return }
        if loading { waiters.append(done); return }
        loading = true
        waiters.append(done)
        DispatchQueue.global(qos: .userInitiated).async {
            log("钥匙串读取: 开始（首次会弹授权窗，答完前不再重复请求）")
            let v = readKeychain()
            DispatchQueue.main.async {
                loading = false
                didAttempt = true
                cache = v
                log("钥匙串读取: 结束（\(v == nil ? "无凭据" : "已取到")）")
                let ws = waiters
                waiters = []
                ws.forEach { $0(v) }
            }
        }
    }

    public static var cached: VaultCredential? { cache }

    public static func takeMissingNotice() -> Bool {
        if missingNoticeShown { return false }
        missingNoticeShown = true
        return true
    }

    public static func save(user: String, password: String) {
        guard let data = password.data(using: .utf8) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecAttrAccount as String] = user
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "CanvasBar · Canvas 登录"
        SecItemAdd(add as CFDictionary, nil)
        cache = VaultCredential(user: user, password: password)
        didAttempt = true
        missingNoticeShown = false
    }

    private static func readKeychain() -> VaultCredential? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? [String: Any],
              let raw = d[kSecValueData as String] as? Data,
              let pass = String(data: raw, encoding: .utf8) else { return nil }
        return VaultCredential(user: (d[kSecAttrAccount as String] as? String) ?? "", password: pass)
    }

    public static func clear() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(q as CFDictionary)
        cache = nil
        didAttempt = true
    }
}

// MARK: - API Token（Keychain，仅当用户开启 Token 模式时才读取）

public enum TokenVault {
    private static let service = "local.chester.canvasbar.token"
    private static let account = "canvas-api-token"
    private static let lock = NSLock()
    private static var cache: String?
    private static var didAttempt = false

    public static func get() -> String? {
        guard Cfg.useApiToken else { return nil }
        lock.lock()
        if let c = cache { lock.unlock(); return c }
        if didAttempt { lock.unlock(); return nil }
        lock.unlock()

        let val = readKeychain()
        lock.lock()
        cache = val
        didAttempt = true
        lock.unlock()
        return val
    }

    public static var cached: String? {
        lock.lock(); defer { lock.unlock() }
        return cache
    }

    public static func save(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecAttrAccount as String] = account
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "CanvasBar · Canvas API Token"
        SecItemAdd(add as CFDictionary, nil)

        lock.lock()
        cache = trimmed
        didAttempt = true
        lock.unlock()
    }

    public static func clear() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(q as CFDictionary)
        lock.lock()
        cache = nil
        didAttempt = true
        lock.unlock()
    }

    private static func readKeychain() -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let raw = out as? Data,
              let s = String(data: raw, encoding: .utf8),
              !s.isEmpty else { return nil }
        return s
    }
}

// MARK: - 会话 Cookie 镜像存储（session-cookies.json，0600 权限，免唤醒 WebKit）

public enum CookieVault {
    private struct PersistedCookie: Codable {
        let name: String
        let value: String
        let domain: String
        let path: String
        let expiresTimestamp: TimeInterval?
        let isSecure: Bool
        let isHTTPOnly: Bool

        init?(from c: HTTPCookie, defaultExpiry: Date) {
            guard !c.name.isEmpty, !c.domain.isEmpty else { return nil }
            self.name = c.name
            self.value = c.value
            self.domain = c.domain
            self.path = c.path.isEmpty ? "/" : c.path
            self.expiresTimestamp = (c.expiresDate ?? defaultExpiry).timeIntervalSince1970
            self.isSecure = c.isSecure
            self.isHTTPOnly = c.isHTTPOnly
        }

        func toHTTPCookie() -> HTTPCookie? {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path,
            ]
            if let ts = expiresTimestamp {
                props[.expires] = Date(timeIntervalSince1970: ts)
            }
            if isSecure { props[.secure] = "TRUE" }
            return HTTPCookie(properties: props)
        }
    }

    private static let lock = NSLock()
    private static var memCache: [HTTPCookie]?
    public static var storageURL: URL { supportDir.appendingPathComponent("session-cookies.json") }

    public static func hasStoredCookies() -> Bool {
        FileManager.default.fileExists(atPath: storageURL.path)
    }

    public static func loadCookies() -> [HTTPCookie] {
        lock.lock()
        if let cached = memCache {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let data = try? Data(contentsOf: storageURL),
              let list = try? JSONDecoder().decode([PersistedCookie].self, from: data) else {
            return []
        }
        let now = Date()
        let cookies = list.compactMap { $0.toHTTPCookie() }.filter { c in
            c.expiresDate.map { $0 > now } ?? true
        }
        lock.lock()
        memCache = cookies
        lock.unlock()
        return cookies
    }

    public static func saveCookies(_ cookies: [HTTPCookie]) {
        let host = Cfg.host.lowercased()
        let rootDomain = Cfg.cookieRootDomain()
        let defaultExpiry = Date().addingTimeInterval(30 * 24 * 3600)
        let now = Date()

        let filtered = cookies.filter { c in
            if let exp = c.expiresDate, exp <= now { return false }
            var d = c.domain.lowercased()
            while d.hasPrefix(".") { d.removeFirst() }
            return !d.isEmpty && (host.hasSuffix(d) || d == rootDomain || d.hasSuffix("." + rootDomain))
        }

        let persisted = filtered.compactMap { PersistedCookie(from: $0, defaultExpiry: defaultExpiry) }
        let materialized = persisted.compactMap { $0.toHTTPCookie() }

        lock.lock()
        memCache = materialized
        lock.unlock()

        writeToDisk(persisted)
    }

    public static func mergeResponseCookies(_ newCookies: [HTTPCookie]) {
        guard !newCookies.isEmpty else { return }
        var existing = loadCookies()
        for nc in newCookies {
            existing.removeAll { $0.name == nc.name && $0.domain.caseInsensitiveCompare(nc.domain) == .orderedSame && $0.path == nc.path }
            existing.append(nc)
        }
        saveCookies(existing)
    }

    public static func clear() {
        lock.lock()
        memCache = []
        lock.unlock()
        try? FileManager.default.removeItem(at: storageURL)
    }

    private static func writeToDisk(_ list: [PersistedCookie]) {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: storageURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }
}

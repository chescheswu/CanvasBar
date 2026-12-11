import AppKit
import Foundation
import WebKit
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 按需生灭的 WKWebView 认证管理器（用完即焚，零常驻 WebKit 进程）

private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: AuthManager?
    init(_ target: AuthManager) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handleScriptMessage(message)
    }
}

@MainActor
public final class AuthManager: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    public static let shared = AuthManager()

    private var loginWV: WKWebView?
    private var loginWindow: NSWindow?
    private var loginTimer: Timer?
    private var pendingLoginUser: String?
    private var pendingLoginPass: String?
    private var lastLoginURLSeen: String?
    private var loginCookieSig: String?
    private var loginVerifyBusy = false
    private var loginVerifyAt: Date?
    private var loginFinished = false
    private var samlAutoSubmitCount = 0
    private var lastSamlAutoSubmitURL: String?

    private var hiddenWV: WKWebView?
    private var hiddenWindow: NSWindow?
    private var lastSilentNavError: String?
    private var lastSilentNavErrorAt: Date?
    private var activeSilentRelogin: Task<Bool, Never>?

    private override init() { super.init() }

    // MARK: 一次性从旧 WebKit binarycookies 迁移到 CookieVault

    public func migrateCookiesFromWebKitIfNeeded() async {
        guard !CookieVault.hasStoredCookies() else { return }
        let httpStorages = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/HTTPStorages/local.chester.canvasbar.binarycookies")
        guard FileManager.default.fileExists(atPath: httpStorages.path) else {
            return
        }
        log("检测到历史 WebKit Cookie，正在迁移至原生 CookieVault…")
        let cookies: [HTTPCookie] = await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        if !cookies.isEmpty {
            CookieVault.saveCookies(cookies)
            log("Cookie 迁移完成：已导入 \(CookieVault.loadCookies().count) 条有效 Cookie")
        }
    }

    // MARK: 静默重登（仅当原生 Cookie 失效且非 Token 模式时按需拉起，用完立即销毁）

    public func silentRelogin() async -> Bool {
        if let existing = activeSilentRelogin {
            return await existing.value
        }
        let task = Task<Bool, Never> { @MainActor in
            await self.performSilentRelogin()
        }
        activeSilentRelogin = task
        let ok = await task.value
        activeSilentRelogin = nil
        return ok
    }

    private func performSilentRelogin() async -> Bool {
        guard let originURL = URL(string: Cfg.origin) else { return false }
        log("静默重登：按需创建临时 WebView 检查 SSO 会话…")

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), configuration: cfg)
        wv.navigationDelegate = self
        let win = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 1200, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        win.isReleasedWhenClosed = false
        win.isOpaque = false
        win.alphaValue = 0
        let cv = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        win.contentView = cv
        cv.addSubview(wv)
        win.orderOut(nil)

        hiddenWV = wv
        hiddenWindow = win
        lastSilentNavError = nil
        lastSilentNavErrorAt = nil

        defer {
            teardownSilentWebView()
        }

        wv.load(URLRequest(url: originURL))
        try? await Task.sleep(nanoseconds: 700_000_000)

        let deadline = Date().addingTimeInterval(35)
        var canvasFail = 0
        while Date() < deadline {
            if wv.isLoading {
                // 等导航链完成
            } else if isCanvasURL(wv.url) {
                let cookies = await fetchAllWebKitCookies(from: wv)
                CookieVault.saveCookies(cookies)
                if await CanvasClient.shared.verifySelf() {
                    log("静默重登：OK（原生接口验证通过）")
                    AppState.shared.authState = .connected
                    NotificationManager.shared.resetAuthExpiredThrottle()
                    return true
                }
                canvasFail += 1
                if (wv.url?.path.lowercased().contains("/login") ?? false) || canvasFail >= 5 {
                    break
                }
            } else if await isLoginPageNeedingUser(wv) {
                log("静默重登：遇到密码登录页，需用户手动登录")
                break
            } else if let e = lastSilentNavError, let t = lastSilentNavErrorAt, Date().timeIntervalSince(t) < 3 {
                log("静默重登：导航错误（\(e)）")
                break
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
        }

        log("静默重登：FAIL（url=\(wv.url?.absoluteString.prefix(120) ?? "nil")）")
        return false
    }

    private func teardownSilentWebView() {
        hiddenWV?.stopLoading()
        hiddenWV?.navigationDelegate = nil
        hiddenWV?.uiDelegate = nil
        hiddenWV?.configuration.userContentController.removeAllScriptMessageHandlers()
        hiddenWV?.configuration.userContentController.removeAllUserScripts()
        hiddenWV?.removeFromSuperview()
        hiddenWV = nil
        hiddenWindow?.orderOut(nil)
        hiddenWindow?.close()
        hiddenWindow = nil
        log("静默重登：临时 WebView 已彻底销毁")
    }

    // MARK: 登录窗口（用完即焚）

    public func showLogin() {
        if let w = loginWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let loginURL = URL(string: Cfg.origin + "/login") else { return }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "登录 Canvas · \(Cfg.host)（登录后自动关闭）"
        win.isReleasedWhenClosed = false
        win.delegate = self

        let content = win.contentView ?? NSView(frame: .zero)
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        cfg.userContentController.add(WeakScriptHandler(self), name: "login")
        cfg.userContentController.addUserScript(
            WKUserScript(source: Self.credentialCaptureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        let wv = WKWebView(frame: content.bounds, configuration: cfg)
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.load(URLRequest(url: loginURL))
        content.addSubview(wv)

        win.center()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)

        loginWV = wv
        loginWindow = win
        lastLoginURLSeen = nil
        loginFinished = false
        loginVerifyAt = nil
        loginCookieSig = nil
        samlAutoSubmitCount = 0
        lastSamlAutoSubmitURL = nil
        snapshotLoginCookies()
        log("登录窗口已打开")

        loginTimer?.invalidate()
        loginTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { t.invalidate(); return }
                guard self.loginWindow != nil else {
                    t.invalidate()
                    self.loginTimer = nil
                    return
                }
                self.tryFinishLogin()
            }
        }
    }

    private func teardownLoginWindow() {
        loginTimer?.invalidate()
        loginTimer = nil
        loginWV?.stopLoading()
        loginWV?.navigationDelegate = nil
        loginWV?.uiDelegate = nil
        loginWV?.configuration.userContentController.removeAllScriptMessageHandlers()
        loginWV?.configuration.userContentController.removeAllUserScripts()
        loginWV?.removeFromSuperview()
        loginWV = nil
        loginWindow?.delegate = nil
        loginWindow?.orderOut(nil)
        loginWindow?.close()
        loginWindow = nil
        samlAutoSubmitCount = 0
        lastSamlAutoSubmitURL = nil
    }

    // MARK: 登录成功判定

    private func tryFinishLogin() {
        guard let wv = loginWV, loginWindow != nil, !loginFinished else { return }
        let u = wv.url?.absoluteString ?? "nil"
        if u != lastLoginURLSeen {
            lastLoginURLSeen = u
            log("登录窗 URL: \(u.prefix(120))")
        }
        if isCanvasURL(wv.url), !wv.isLoading {
            Task { @MainActor in
                if await self.fetchSelfOK(wv) {
                    await self.finishLoginSuccess()
                }
            }
        }
        checkLoginCookieChange()
    }

    private func snapshotLoginCookies() {
        guard let wv = loginWV else { return }
        wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let sig = CookieMatcher.signature(cookies: cookies, forHost: Cfg.host)
            Task { @MainActor in
                AuthManager.shared.loginCookieSig = sig
            }
        }
    }

    private func checkLoginCookieChange() {
        guard let wv = loginWV, loginWindow != nil, !loginVerifyBusy, !loginFinished else { return }
        wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let sig = CookieMatcher.signature(cookies: cookies, forHost: Cfg.host)
            Task { @MainActor in
                let me = AuthManager.shared
                guard me.loginWindow != nil, !me.loginFinished else { return }
                if let base = me.loginCookieSig, base != sig {
                    me.loginCookieSig = sig
                    await me.verifyLoginSilently(cookies: cookies)
                } else if me.loginCookieSig == nil {
                    me.loginCookieSig = sig
                }
            }
        }
    }

    private func verifyLoginSilently(cookies: [HTTPCookie]) async {
        guard loginWindow != nil, !loginVerifyBusy, !loginFinished else { return }
        if let t = loginVerifyAt, Date().timeIntervalSince(t) < 6 { return }
        loginVerifyBusy = true
        loginVerifyAt = Date()
        defer { loginVerifyBusy = false }
        CookieVault.saveCookies(cookies)
        if await CanvasClient.shared.verifySelf() {
            await finishLoginSuccess()
        }
    }

    private func finishLoginSuccess() async {
        guard !loginFinished, let wv = loginWV, loginWindow != nil else { return }
        loginFinished = true
        log("登录成功")

        let cookies = await fetchAllWebKitCookies(from: wv)
        CookieVault.saveCookies(cookies)
        log("CookieVault 已落盘 \(CookieVault.loadCookies().count) 条 Cookie")

        if let u = pendingLoginUser, let p = pendingLoginPass, !u.isEmpty, !p.isEmpty {
            LoginVault.save(user: u, password: p)
            log("登录页填充: 凭据已存入钥匙串（\(u)）")
        }
        pendingLoginUser = nil
        pendingLoginPass = nil

        teardownLoginWindow()
        loginFinished = false

        AppState.shared.authState = Cfg.useApiToken ? .tokenMode : .connected
        NotificationManager.shared.resetAuthExpiredThrottle()
        AppState.shared.progress = "✅ 登录成功，开始同步…"
        await SyncEngine.shared.syncAll()
    }

    // MARK: WKNavigationDelegate / WKUIDelegate / NSWindowDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === loginWV {
            log("登录窗 page didFinish: \(webView.url?.absoluteString.prefix(120) ?? "nil")")
            Task { @MainActor in self.tryFinishLogin() }
            checkSamlSubmitPage(on: webView)
            checkKmsi(on: webView)
            enablePasswordAutoFill(on: webView)
            autoFillLogin(on: webView)
        }
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === loginWV {
            log("登录窗 开始加载: \(webView.url?.absoluteString.prefix(110) ?? "nil")")
        }
    }

    public func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if webView === loginWV {
            log("登录窗 重定向: \(webView.url?.absoluteString.prefix(110) ?? "nil")")
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === hiddenWV {
            let ns = error as NSError
            if ns.code != NSURLErrorCancelled {
                lastSilentNavError = "\(ns.code) \(ns.localizedDescription)"
                lastSilentNavErrorAt = Date()
            }
        }
        log("导航失败: \(error.localizedDescription)")
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === hiddenWV {
            let ns = error as NSError
            if ns.code != NSURLErrorCancelled {
                lastSilentNavError = "\(ns.code) \(ns.localizedDescription)"
                lastSilentNavErrorAt = Date()
            }
        }
        if webView === loginWV {
            log("登录窗 加载失败: \(error.localizedDescription)")
        }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        let scheme = (url?.scheme ?? "").lowercased()
        let ok = scheme.isEmpty || scheme == "about" || scheme == "data" || scheme == "http" || scheme == "https"
        guard webView === loginWV else {
            decisionHandler(ok ? .allow : .cancel)
            return
        }
        if ok {
            decisionHandler(.allow)
        } else {
            log("登录窗 拦截外部协议跳转: \(url?.absoluteString.prefix(100) ?? "nil")")
            decisionHandler(.cancel)
        }
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url,
           let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            log("登录窗 新窗口请求 → 转为当前窗口继续: \(u.absoluteString.prefix(100))")
            loginWV?.load(URLRequest(url: u))
        }
        return nil
    }

    public func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === loginWindow else { return }
        if !loginFinished { log("登录窗口已关闭") }
        teardownLoginWindow()
        loginFinished = false
    }

    // MARK: JS 辅助与凭据捕获

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard message.name == "login",
              let body = message.body as? [String: Any],
              let kind = body["kind"] as? String else { return }
        switch kind {
        case "credentials":
            let u = body["user"] as? String ?? ""
            let p = body["pass"] as? String ?? ""
            guard !p.isEmpty else { return }
            pendingLoginUser = u
            pendingLoginPass = p
            log("登录页填充: 已捕获提交的凭据（\(u.isEmpty ? "用户名空" : u)）")
        default:
            break
        }
    }

    private func fetchAllWebKitCookies(from wv: WKWebView) async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
    }

    private func callJS(_ body: String, on wv: WKWebView) async throws -> String {
        let result = try await wv.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        if let s = result as? String { return s }
        if result == nil || result is NSNull { return "null" }
        return String(describing: result!)
    }

    private func fetchSelfOK(_ wv: WKWebView) async -> Bool {
        guard isCanvasURL(wv.url) else { return false }
        let body = """
        try {
            const r = await fetch('/api/v1/users/self', {credentials: 'include'});
            return JSON.stringify({ok: r.ok, status: r.status});
        } catch (e) { return JSON.stringify({ok: false}); }
        """
        guard let raw = try? await callJS(body, on: wv),
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ok = obj["ok"] as? Bool else { return false }
        return ok
    }

    private func isLoginPageNeedingUser(_ wv: WKWebView) async -> Bool {
        let probe = """
        try { return document.querySelector('input[type="password"]') ? 'YES' : 'NO'; }
        catch (e) { return 'NO'; }
        """
        return (try? await callJS(probe, on: wv)) == "YES"
    }

    private func checkSamlSubmitPage(on wv: WKWebView) {
        let probe = """
        try {
            if (document.querySelector('input[type="password"]')) return 'LOGIN_FORM';
            var fs = Array.from(document.forms || []);
            var f = fs.find(function(x){
                return !!(x.querySelector && (x.querySelector('input[name="SAMLResponse"]') || x.querySelector('input[name="wresult"]')));
            });
            return f ? 'YES' : 'NO';
        } catch (e) { return 'NO'; }
        """
        Task { @MainActor in
            guard self.loginWV === wv, self.loginWindow != nil, !self.loginFinished else { return }
            guard self.samlAutoSubmitCount < 2 else { return }
            guard let r = try? await self.callJS(probe, on: wv), r == "YES" else { return }
            let u0 = wv.url?.absoluteString
            guard u0 != self.lastSamlAutoSubmitURL else { return }
            log("登录窗：检测到 SAML 递交页，等待自动跳转…")
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard self.loginWV === wv, self.loginWindow != nil, !self.loginFinished,
                  wv.url?.absoluteString == u0, !wv.isLoading, self.samlAutoSubmitCount < 2 else { return }
            let submit = """
            try {
                if (document.querySelector('input[type="password"]')) return 'LOGIN_FORM';
                var fs = Array.from(document.forms || []);
                var f = fs.find(function(x){
                    return !!(x.querySelector && (x.querySelector('input[name="SAMLResponse"]') || x.querySelector('input[name="wresult"]')));
                });
                if (f) { f.submit(); return 'SUBMITTED'; }
                return 'GONE';
            } catch (e) { return 'ERR:' + e; }
            """
            if let r2 = try? await self.callJS(submit, on: wv), r2 == "SUBMITTED" {
                self.samlAutoSubmitCount += 1
                self.lastSamlAutoSubmitURL = u0
                log("登录窗：SAML 递交页 3.5 秒未跳转，已协助提交（第 \(self.samlAutoSubmitCount) 次）")
            }
        }
    }

    private func checkKmsi(on wv: WKWebView) {
        let js = """
        try {
            var cbs = Array.from(document.querySelectorAll('input[type=checkbox]'));
            var hit = cbs.find(function(c){ return /kmsi|keep.*(sign|log)|remember|stay.*sign|保持|记住/i.test(
                (c.name||'') + ' ' + (c.id||'') + ' ' + (c.getAttribute('aria-label')||'')); });
            if (!hit) return 'NONE';
            if (hit.checked) return 'ALREADY';
            hit.checked = true;
            hit.dispatchEvent(new Event('change', {bubbles: true}));
            return 'CHECKED';
        } catch (e) { return 'ERR:' + e; }
        """
        Task { @MainActor in
            guard self.loginWV === wv else { return }
            if let r = try? await self.callJS(js, on: wv), r == "CHECKED" {
                log("登录窗：检测到「保持登录」，已自动勾选")
            }
        }
    }

    private func enablePasswordAutoFill(on wv: WKWebView) {
        let js = """
        try {
            var u = document.querySelector('input[name="UserName"],input[name="username"],input[type="email"],input[autocomplete="username"]');
            var p = document.querySelector('input[name="Password"],input[name="password"],input[type="password"]');
            if (u) { u.setAttribute('autocomplete', 'username'); u.removeAttribute('readonly'); }
            if (p) { p.setAttribute('autocomplete', 'current-password'); p.removeAttribute('readonly'); }
            return 'OK';
        } catch (e) { return 'ERR'; }
        """
        Task { @MainActor in
            guard self.loginWV === wv else { return }
            _ = try? await self.callJS(js, on: wv)
        }
    }

    private static let credentialCaptureJS = """
    document.addEventListener('submit', function(){
        try {
            var p = document.querySelector('input[type="password"]');
            var u = document.querySelector('input[name="UserName"],input[name="username"],input[type="email"]');
            if (p && p.value) {
                window.webkit.messageHandlers.login.postMessage({kind:'credentials', user: (u && u.value) || '', pass: p.value});
            }
        } catch (e) {}
    }, true);
    """

    private func autoFillLogin(on wv: WKWebView) {
        LoginVault.load { [weak self] v in
            guard let self, self.loginWV === wv, !self.loginFinished else { return }
            guard let v else {
                if LoginVault.takeMissingNotice() {
                    log("登录页自动填充: 钥匙串无凭据（偏好设置 →「账号与站点」）")
                }
                return
            }
            self.fillLoginForm(on: wv, user: v.user, password: v.password)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard self.loginWV === wv, !self.loginFinished else { return }
                self.fillLoginForm(on: wv, user: v.user, password: v.password)
            }
        }
    }

    private func fillLoginForm(on wv: WKWebView?, user: String, password: String) {
        guard let wv else { return }
        let js = """
        var q = function(s){ return document.querySelector(s); };
        var u = q('input[name="UserName"],input[name="username"],input[type="email"]');
        var p = q('input[name="Password"],input[name="password"],input[type="password"]');
        var set = function(el, v){
            var d = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
            if (d && d.set) { d.set.call(el, v); } else { el.value = v; }
            el.dispatchEvent(new Event('input', {bubbles: true}));
            el.dispatchEvent(new Event('change', {bubbles: true}));
        };
        if (u) set(u, user);
        if (p) set(p, password);
        return (u ? 'u' : '-') + (p ? 'p' : '-');
        """
        Task { @MainActor in
            guard self.loginWV === wv else { return }
            _ = try? await wv.callAsyncJavaScript(js, arguments: ["user": user, "password": password],
                                                  in: nil, contentWorld: .page)
        }
    }
}

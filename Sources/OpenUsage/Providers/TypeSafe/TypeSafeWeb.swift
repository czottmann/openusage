import WebKit

@MainActor
final class TypeSafeWeb: NSObject, WKNavigationDelegate, NSWindowDelegate {
    nonisolated static let billing = URL(string: "https://console.typesafe.ai/billing")!
    private static var active: [UUID: TypeSafeWeb] = [:]
    private var completion: CheckedContinuation<ProviderUsage, Error>?
    private var deadline: Task<Void, Never>?
    private var web: WKWebView?
    private var window: NSWindow?
    private let id: UUID
    private let interactive: Bool
    private var checking = false
    private var manualCheck = false
    private var showingChallenge = false

    private init(id: UUID, interactive: Bool) {
        self.id = id
        self.interactive = interactive
    }

    static func authorize(_ id: UUID) async throws {
        WebSessionCleanup(defaults: .standard).register(id)
        _ = try await TypeSafeWeb(id: id, interactive: true).read()
    }

    static func usage(_ id: UUID) async throws -> ProviderUsage {
        try await TypeSafeWeb(id: id, interactive: false).read()
    }

    static func cancel(_ id: UUID) {
        active[id]?.finish(.failure(CancellationError()))
    }

    private func read() async throws -> ProviderUsage {
        try Task.checkCancellation()
        guard Self.active[id] == nil else { throw ProviderError.connectionFailed }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                Self.active[id] = self
                let config = WKWebViewConfiguration()
                config.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
                if let proxy = ProxyConfig.load() { config.websiteDataStore.proxyConfigurations = [proxy.proxyConfiguration] }
                let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 700), configuration: config)
                web = view
                view.navigationDelegate = self
                if interactive { showLogin(view) }
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: self?.interactive == true ? .seconds(300) : .seconds(20)) }
                    catch { return }
                    self?.finish(.failure(ProviderError.connectionFailed))
                }
                loadBilling()
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
    }

    private func showLogin(_ view: WKWebView) {
        let panel = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window = panel
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.title = "TypeSafe"
        panel.contentView = view
        // A single-page console can finish sign-in without another navigation callback.
        let accessory = NSTitlebarAccessoryViewController()
        let button = NSButton(title: String(localized: "Check Billing"), target: self, action: #selector(checkBilling))
        button.sizeToFit()
        accessory.view = button
        accessory.layoutAttribute = .right
        panel.addTitlebarAccessoryViewController(accessory)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func checkBilling() {
        guard !checking else { return }
        manualCheck = true
        loadBilling()
    }

    private func loadBilling() {
        web?.load(URLRequest(url: Self.billing, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    nonisolated static func isBilling(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == billing.host && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil && ["/billing", "/billing/"].contains(url.path(percentEncoded: true))
    }

    // A nil target is a popup. Check it before WebKit drops the new window.
    nonisolated static func loginError(for url: URL?, mainFrame: Bool?) -> ProviderError? {
        guard mainFrame != false, url?.host?.lowercased() == "accounts.google.com" else { return nil }
        return .unavailable("Google sign-in is unavailable in OpenUsage. Use your TypeSafe email sign-in instead.")
    }

    private func allow(_ url: URL?, mainFrame: Bool?) -> Bool {
        guard completion != nil, let url else { return false }
        if interactive, let error = Self.loginError(for: url, mainFrame: mainFrame) {
            finish(.failure(error))
            return false
        }
        guard let mainFrame else { return false }
        if interactive, !mainFrame, ["about:blank", "about:srcdoc"].contains(url.absoluteString) { return true }
        guard url.scheme == "https", (url.port ?? 443) == 443, url.user == nil, url.password == nil else { return false }
        if interactive, let host = url.host?.lowercased() {
            if !mainFrame && host == "challenges.cloudflare.com" { return true }
            return host == "typesafe.ai" || host.hasSuffix(".typesafe.ai")
        }
        if Self.isBilling(url) { return true }
        if mainFrame { finish(.failure(ProviderError.signInExpired(.typesafe))) }
        return false
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        allow(action.request.url, mainFrame: action.targetFrame?.isMainFrame) ? .allow : .cancel
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard allow(response.response.url, mainFrame: response.isForMainFrame) else { return .cancel }
        guard response.isForMainFrame, let http = response.response as? HTTPURLResponse else { return .allow }
        showingChallenge = http.value(forHTTPHeaderField: "cf-mitigated") == "challenge"
        if interactive && showingChallenge { return .allow }
        do {
            try TypeSafeUsageMapper.requireSuccess(status: http.statusCode,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After"), challenge: showingChallenge)
            return .allow
        } catch {
            finish(.failure(error))
            return .cancel
        }
    }

    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
        if let host = view.url?.host { window?.title = "TypeSafe · " + host }
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        guard !showingChallenge, let url = view.url, Self.isBilling(url), !checking else { return }
        checking = true
        view.callAsyncJavaScript(TypeSafeUsageMapper.script, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self else { return }
            checking = false
            guard let current = web?.url, Self.isBilling(current) else {
                if !interactive { finish(.failure(ProviderError.signInExpired(.typesafe))) }
                return
            }
            guard case .success(let value) = result, let fields = value as? [String: String] else {
                finish(.failure(ProviderError.connectionFailed))
                return
            }
            do {
                finish(.success(try TypeSafeUsageMapper.usage(fields)))
            } catch ProviderError.signInExpired where interactive && !manualCheck {
                // A client-side sign-in page can initially keep the /billing URL.
                return
            } catch {
                finish(.failure(error))
            }
        }
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { finish(.failure(ProviderError.connectionFailed)) }
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(ProviderError.connectionFailed))
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        finish(.failure(ProviderError.connectionFailed))
    }

    func windowWillClose(_ notification: Notification) { finish(.failure(LoginError.cancelled)) }

    private func finish(_ result: Result<ProviderUsage, Error>) {
        guard let completion else { return }
        self.completion = nil
        Self.active[id] = nil
        deadline?.cancel()
        web?.navigationDelegate = nil
        web?.stopLoading()
        web = nil
        window?.delegate = nil
        window?.orderOut(nil)
        window = nil
        if case .failure(let error as ProviderError) = result {
            AppLog.error(LogTag.auth("typesafe"), "Billing check failed: \(error.logDescription)")
        }
        completion.resume(with: result)
    }
}

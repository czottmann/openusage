import WebKit

enum MistralDestination { case login, callback, billing, sso, blocked }

func mistralDestination(_ url: URL, login: Bool, method: String, form: Bool, mainFrame: Bool = true) -> MistralDestination {
    if login && !mainFrame && (url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc") {
        return .login
    }
    guard url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return .blocked }
    if mainFrame && login && method == "GET" && url.scheme == "http" && host == "127.0.0.1" &&
        url.port == 8766 && url.path(percentEncoded: true) == "/callback" && url.fragment == nil {
        return .callback
    }
    guard url.scheme == "https", (url.port ?? 443) == 443 else { return .blocked }
    if login {
        if !mainFrame && host == "challenges.cloudflare.com" { return .login }
        return host == "mistral.ai" || host.hasSuffix(".mistral.ai") ? .login : .blocked
    }
    guard method == "GET", !form else { return .blocked }
    if !mainFrame { return host == "admin.mistral.ai" ? .billing : .blocked }
    if host == "auth.mistral.ai" { return .sso }
    if host == "admin.mistral.ai", ["/organization/billing","/organization/billing/"].contains(url.path(percentEncoded:true)) {
        return .billing
    }
    return .blocked
}

enum MistralWebHost: String {
    case auth, admin, callback, challenge, mistral, other

    init(_ url: URL) {
        switch url.host?.lowercased() {
        case "auth.mistral.ai": self = .auth
        case "admin.mistral.ai": self = .admin
        case "127.0.0.1": self = .callback
        case "challenges.cloudflare.com": self = .challenge
        case "mistral.ai": self = .mistral
        default: self = .other
        }
    }
}

/// Keep the login view through the OAuth exchange and admin SSO. After a restart
/// WebKit reopens the persistent store for this sign-in only.
@MainActor
final class MistralWeb: NSObject, WKNavigationDelegate, NSWindowDelegate {
    nonisolated static let callback = "http://127.0.0.1:8766/callback"
    private static let billing = URL(string: "https://admin.mistral.ai/organization/billing")!
    private static var active: [UUID: MistralWeb] = [:]
    private static var parked: [UUID: MistralWeb] = [:]
    private let id: UUID
    private var state: String?
    private var preparing = false
    private var checking = false
    private var stage: String { state != nil ? "login" : preparing ? "prepare" : "billing" }
    private var web: WKWebView?
    private var window: NSWindow?
    private var completion: CheckedContinuation<String, Error>?
    private var deadline: Task<Void, Never>?
    private var balance = MistralPrepaid.unavailable

    private init(id: UUID, state: String?) {
        self.id = id
        self.state = state
    }

    static func authorize(_ url: URL, session: UUID, state: String) async throws -> String {
        MistralWebCleanup(defaults: .standard).register(session)
        return try await MistralWeb(id: session, state: state).navigate(url)
    }

    static func prepareBilling(_ id: UUID) async {
        let reader = MistralWeb(id: id, state: nil)
        reader.preparing = true
        do { _ = try await reader.navigate(billing) }
        catch { AppLog.debug(.auth, "Mistral web prepare failed") }
    }

    static func prepaid(_ id: UUID) async -> MistralPrepaid {
        let reader = MistralWeb(id: id, state: nil)
        do { _ = try await reader.navigate(billing) }
        catch { AppLog.debug(.auth, "Mistral web billing stopped") }
        return reader.balance
    }

    static func remove(_ id: UUID, defaults: UserDefaults = .standard, vault: any CredentialVault = KeychainCredentialVault()) {
        parked[id] = nil
        active[id]?.finish(.failure(CancellationError()))
        let cleanup = MistralWebCleanup(defaults: defaults)
        cleanup.enqueue(id)
        Task { await cleanup.retry(vault: vault) }
    }

    private func navigate(_ url: URL) async throws -> String {
        try Task.checkCancellation()
        guard Self.active[id] == nil else { throw LoginError.cancelled }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                Self.active[id] = self
                let view: WKWebView
                if let previous = Self.parked.removeValue(forKey: id)?.web {
                    AppLog.debug(.auth, "Mistral web \(stage) reuse")
                    view = previous
                } else {
                    AppLog.debug(.auth, "Mistral web \(stage) open store")
                    let config = WKWebViewConfiguration()
                    config.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
                    if let proxy = ProxyConfig.load() { config.websiteDataStore.proxyConfigurations = [proxy.proxyConfiguration] }
                    view = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 700), configuration: config)
                }
                web = view
                view.navigationDelegate = self
                if state != nil {
                    let panel = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                    window = panel
                    panel.delegate = self
                    panel.isReleasedWhenClosed = false
                    panel.isRestorable = false
                    panel.title = String(localized: "Sign In with Mistral")
                    panel.contentView = view
                    panel.center()
                    panel.makeKeyAndOrderFront(nil)
                }
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: self?.state == nil ? .seconds(20) : .seconds(300)) }
                    catch { return }
                    AppLog.debug(.auth, "Mistral web navigation timed out")
                    self?.finish(.failure(ProviderError.connectionFailed))
                }
                if !preparing, state == nil, let current = view.url, !view.isLoading,
                   mistralDestination(current, login: false, method: "GET", form: false) == .billing {
                    checkBalance(view)
                } else {
                    view.load(URLRequest(url: url))
                }
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
    }

    private func finish(_ result: Result<String, Error>) {
        guard let completion else { return }
        self.completion = nil
        Self.active[id] = nil
        deadline?.cancel()
        if case .success = result, state != nil || preparing || checking {
            // An idle delegate denies all navigation until the next stage takes ownership.
            state = nil
            Self.parked[id] = self
        } else {
            web?.navigationDelegate = nil
            web?.stopLoading()
            web = nil
        }
        window?.delegate = nil
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        completion.resume(with: result)
    }

    func windowWillClose(_ notification: Notification) { finish(.failure(LoginError.cancelled)) }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard completion != nil, !checking, let url = action.request.url, let frame = action.targetFrame else { return .cancel }
        let form = action.navigationType == .formSubmitted || action.navigationType == .formResubmitted
        let target = mistralDestination(url, login: state != nil, method: action.request.httpMethod ?? "", form: form, mainFrame: frame.isMainFrame)
        if frame.isMainFrame {
            AppLog.debug(.auth, "Mistral web \(stage) action \(MistralWebHost(url).rawValue) \(target)")
        }
        switch target {
        case .login, .billing, .sso: return .allow
        case .callback:
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard items.filter({ $0.name == "state" }).map(\.value) == [state],
                  items.filter({ $0.name == "code" }).count == 1,
                  let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty,
                  !items.contains(where: { $0.name == "error" }) else {
                finish(.failure(LoginError.invalidCallback))
                return .cancel
            }
            finish(.success(code))
        case .blocked:
            if frame.isMainFrame { blocked() }
        }
        return .cancel
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard completion != nil, !checking, let url = response.response.url else { return .cancel }
        let target = mistralDestination(url, login: state != nil, method: "GET", form: false, mainFrame: response.isForMainFrame)
        if response.isForMainFrame {
            let code = (response.response as? HTTPURLResponse)?.statusCode ?? 0
            AppLog.debug(.auth, "Mistral web \(stage) response \(MistralWebHost(url).rawValue) \(target) HTTP \(code)")
            if state == nil, code >= 400 {
                balance = code == 401 ? .expired : .unavailable
                finish(.failure(ProviderError.invalidResponse))
                return .cancel
            }
        }
        guard target == .login || target == .billing else {
            if response.isForMainFrame { blocked() }
            return .cancel
        }
        return .allow
    }

    private func blocked() {
        if state != nil {
            finish(.failure(LoginError.failed("Sign in directly with Mistral. Third-party sign-in is unavailable.")))
        } else {
            balance = .blocked
            AppLog.debug(.auth, "Mistral web \(stage) blocked")
            finish(.failure(ProviderError.invalidResponse))
        }
    }

    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
        if let host = view.url?.host { window?.title = "Mistral · " + host }
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        guard completion != nil, !checking, state == nil, let url = view.url,
              mistralDestination(url, login: false, method: "GET", form: false) == .billing else { return }
        AppLog.debug(.auth, "Mistral web \(stage) ready")
        if preparing { finish(.success("")) }
        else { checkBalance(view) }
    }

    private func checkBalance(_ view: WKWebView) {
        checking = true
        AppLog.debug(.auth, "Mistral web credits start")
        view.callAsyncJavaScript(MistralPrepaid.script, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self else { return }
            if case .success(let output) = result, let fields = output as? [String: String] {
                balance = MistralPrepaid.parse(fields)
                if let status = fields["status"], status.hasPrefix("HTTP "), let code = Int(status.dropFirst(5)), (100...599).contains(code) {
                    AppLog.debug(.auth, "Mistral web credits HTTP \(code)")
                } else if fields["status"] == "redirect" {
                    AppLog.debug(.auth, "Mistral web credits redirect blocked")
                } else if fields["status"] == "checked" {
                    AppLog.debug(.auth, "Mistral web credits checked")
                } else {
                    AppLog.debug(.auth, "Mistral web credits unavailable")
                }
            } else {
                AppLog.debug(.auth, "Mistral web credits script failed")
            }
            if case .amount = balance { finish(.success("")) }
            else { finish(.failure(ProviderError.invalidResponse)) }
        }
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { finish(.failure(ProviderError.connectionFailed)) }
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(ProviderError.connectionFailed))
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if Self.parked[id] === self { Self.parked[id] = nil }
        finish(.failure(ProviderError.connectionFailed))
    }
}

/// Only store IDs are queued. Read the persisted account list after the synchronous
/// account change, and again on launch if WebKit was busy or the app quit.
@MainActor
struct MistralWebCleanup {
    let defaults: UserDefaults
    private let key = "mistral.pendingWebRemoval"
    private static var removing: Set<UUID> = []

    var pending: Set<UUID> {
        get { Set((defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:))) }
        nonmutating set { defaults.set(newValue.map(\.uuidString), forKey: key) }
    }

    // Keep interactive logins out of the removal queue while another session is deleted.
    private let candidateKey = "mistral.webLoginCandidates"
    var candidates: Set<UUID> {
        get { Set((defaults.stringArray(forKey: candidateKey) ?? []).compactMap(UUID.init(uuidString:))) }
        nonmutating set { defaults.set(newValue.map(\.uuidString), forKey: candidateKey) }
    }

    func register(_ id: UUID) { candidates.insert(id) }

    func adopted(_ accounts: [Account]) {
        guard !candidates.isEmpty else { return }
        candidates.subtract(accounts.compactMap(\.mistralSessionID))
    }

    func recoverInterruptedLogins() {
        guard !candidates.isEmpty else { return }
        pending.formUnion(candidates)
        candidates = []
    }

    func enqueue(_ id: UUID) {
        pending.insert(id)
        candidates.remove(id)
    }

    func retry(vault: any CredentialVault, remove: @MainActor (UUID) async throws -> Void = { id in
        do { try await WKWebsiteDataStore.remove(forIdentifier: id) }
        catch {
            // A just-closed window can retain its store until WebKit releases the view.
            try await Task.sleep(for: .seconds(1))
            try await WKWebsiteDataStore.remove(forIdentifier: id)
        }
    }) async {
        for id in pending {
            // Another retry may have finished this ID while we awaited a different store.
            guard pending.contains(id), !candidates.contains(id), Self.removing.insert(id).inserted else { continue }
            defer { Self.removing.remove(id) }
            do {
                // Check even hidden accounts. An unreadable list must defer deletion.
                struct Reference: Decodable {
                    let id: UUID?
                    let mistralSessionID: UUID?
                }
                if let stored = defaults.object(forKey: AccountStore.storageKey) {
                    guard let data = stored as? Data else { throw CocoaError(.fileReadCorruptFile) }
                    let references = try JSONDecoder().decode([Reference].self, from: data)
                    if references.contains(where: { $0.id == id || $0.mistralSessionID == id }) {
                        pending.remove(id)
                        continue
                    }
                }
                // A crash can leave a newly saved token without an account. Keep the
                // reference check, load and deletion together before yielding the main actor.
                if try vault.load(id)?.mistralSessionID == id {
                    try vault.delete(id)
                }
                try await remove(id)
                pending.remove(id)
            } catch {
                AppLog.error(.auth, "Could not clean up the Mistral sign-in. Will retry on launch.")
            }
        }
    }
}

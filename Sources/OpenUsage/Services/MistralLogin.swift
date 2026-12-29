import Foundation

/// Public Vibe CLI registration. Mistral uses the ID token as its API bearer.
/// Only tokens received directly from the issuer's HTTPS token endpoint enter this flow.
struct MistralLogin: ProviderLogin {
    static let clientID = "829da7e7-628f-4795-829a-8cca609c76d4"
    static let issuer = "https://auth.mistral.ai"
    static let tokenURL = URL(string: issuer + "/oauth2/token")!
    var http: any HTTPClient = URLSessionHTTPClient()
    var chooseWorkspace: (@Sendable ([Workspace]) async throws -> Workspace)?

    struct Workspace: Decodable, Hashable {
        let id: String
        let organizationID: String
        let name: String?
        var organizationName: String?

        enum CodingKeys: String, CodingKey {
            case id, name
            case organizationID = "organization_id"
        }

        var label: String { "\(name?.nilIfEmpty ?? id) (\(organizationName ?? organizationID))" }
    }

    func login(
        prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>
    ) async throws -> (label: String, credential: AccountCredential) {
        let pkce = PKCE.generate()
        let state = UUID().uuidString
        let nonce = UUID().uuidString
        let session = UUID()
        var url = URLComponents(string: Self.issuer + "/oauth2/auth")!
        url.queryItems = [
            "client_id": Self.clientID, "response_type": "code", "redirect_uri": MistralWeb.callback,
            "scope": "openid offline_access email profile", "state": state, "nonce": nonce,
            "audience": "https://api.mistral.ai", "code_challenge_method": "S256", "code_challenge": pkce.challenge
        ].map(URLQueryItem.init)
        do {
            let code = try await MistralWeb.authorize(url.url!, session: session, state: state)
            let response = try await http.postForm(Self.tokenURL, [
                "client_id": Self.clientID, "grant_type": "authorization_code", "code": code,
                "redirect_uri": MistralWeb.callback, "code_verifier": pkce.verifier
            ])
            let login = try await signIn(response.decoded(OAuthTokenResponse.self), nonce: nonce, session: session)
            // Establish admin SSO while the interactive view is still alive, even for Vibe-first
            // sign-ins. Only a verified API refresh may request the actual balance.
            await MistralWeb.prepareBilling(session)
            try Task.checkCancellation()
            return login
        } catch {
            await WebSessionCleanup.remove(session)
            throw error
        }
    }

    func signIn(_ token: OAuthTokenResponse, nonce: String, session: UUID = UUID()) async throws -> (label: String, credential: AccountCredential) {
        let grant = try Self.idGrant(token, nonce: nonce, subject: nil, now: Date())
        guard let claims = ProviderParse.jwtPayload(grant.accessToken), let subject = claims["sub"] as? String else {
            throw LoginError.invalidResponse
        }
        struct Page: Decodable { let workspaces: [Workspace] }
        var workspaces: [Workspace] = []
        for offset in stride(from: 0, to: 1000, by: 100) {
            let url = URL(string: "https://api.mistral.ai/v1/users/me/workspaces?limit=100&offset=\(offset)")!
            let page = try await http.get(url, bearer: grant.accessToken).decoded(Page.self)
            workspaces += page.workspaces
            if page.workspaces.count < 100 { break }
        }
        guard let first = workspaces.first else {
            throw LoginError.failed("Mistral returned no accessible workspaces. Check your membership.")
        }
        do {
            let organizations = try await MistralUsageClient(http: http).organizations(grant.accessToken)
            for index in workspaces.indices {
                let org = workspaces[index].organizationID
                workspaces[index].organizationName = organizations.first { $0.id == org }?.name?.nilIfEmpty
            }
        } catch {
            AppLog.warn(LogTag.auth("mistral"), "Could not load Mistral organization names.")
        }
        let workspace: Workspace
        if workspaces.count == 1 {
            workspace = first
        } else {
            guard let chooseWorkspace else { throw LoginError.cancelled }
            workspace = try await chooseWorkspace(workspaces)
        }
        let org = workspace.organizationID
        guard !org.isEmpty, !workspace.id.isEmpty else { throw LoginError.invalidResponse }
        let email = ProviderParse.text(claims["email"]) ?? "Mistral"
        let label = workspaces.count > 1 ? "\(email) · \(workspace.organizationName ?? org)" : email
        let tokens = OAuthTokens(accessToken: grant.accessToken, refreshToken: grant.refreshToken, expiresAt: grant.expiresAt, extras: [
            OAuthTokens.identityKey: "\(subject.utf8.count):\(subject):\(org)",
            "subject": subject, "organization": org, "workspace": workspace.id, "nonce": nonce,
            "mistral_session": session.uuidString, "mistral_web": "1", "label": label, "organization_name": workspace.organizationName ?? org
        ])
        return (label, .oauth(tokens))
    }

    static func idGrant(_ response: OAuthTokenResponse, nonce: String, subject: String?, now: Date) throws -> OAuthGrant {
        guard let id = response.idToken, let claims = ProviderParse.jwtPayload(id),
              claims["iss"] as? String == issuer,
              claims["aud"] as? String == clientID || (claims["aud"] as? [String])?.contains(clientID) == true,
              claims["azp"] == nil || claims["azp"] as? String == clientID,
              let user = ProviderParse.text(claims["sub"]), subject == nil || subject == user,
              (subject != nil && claims["nonce"] == nil) || claims["nonce"] as? String == nonce,
              let expiry = ProviderParse.jwtExpiry(id), expiry > now else { throw ProviderError.invalidResponse }
        return OAuthGrant(accessToken: id, refreshToken: response.refreshToken, expiresAt: expiry)
    }
}

extension AccountCredential {
    var hasMistralWebSession: Bool {
        guard case .oauth(let tokens) = self else { return false }
        return tokens.extras["mistral_web"] != nil && mistralSessionID != nil
    }

    var mistralSessionID: UUID? {
        guard case .oauth(let tokens) = self else { return nil }
        return tokens.extras["mistral_session"].flatMap(UUID.init(uuidString:))
    }
}

import WebKit

/// Only store IDs are queued. Read the persisted account list after the synchronous
/// account change, and again on launch if WebKit was busy or the app quit.
@MainActor
struct WebSessionCleanup {
    let defaults: UserDefaults
    // Keep the original keys so upgrades recover unfinished Mistral sign-ins.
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
        candidates.subtract(accounts.compactMap { $0.mistralSessionID ?? $0.typeSafeSessionID })
    }

    func recoverInterruptedLogins() {
        guard !candidates.isEmpty else { return }
        pending.formUnion(candidates)
        candidates = []
    }

    static func remove(_ id: UUID, defaults: UserDefaults = .standard, vault: any CredentialVault = KeychainCredentialVault()) {
        MistralWeb.cancel(id)
        TypeSafeWeb.cancel(id)
        let cleanup = WebSessionCleanup(defaults: defaults)
        cleanup.enqueue(id)
        Task { await cleanup.retry(vault: vault) }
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
                    let typeSafeSessionID: UUID?
                }
                if let stored = defaults.object(forKey: AccountStore.storageKey) {
                    guard let data = stored as? Data else { throw CocoaError(.fileReadCorruptFile) }
                    let references = try JSONDecoder().decode([Reference].self, from: data)
                    if references.contains(where: { $0.id == id || $0.mistralSessionID == id || $0.typeSafeSessionID == id }) {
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
                AppLog.error(.auth, "Could not clean up the web sign-in. Will retry on launch.")
            }
        }
    }
}

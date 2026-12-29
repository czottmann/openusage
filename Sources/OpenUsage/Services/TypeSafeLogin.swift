import Foundation

struct TypeSafeLogin: ProviderLogin {
    func login(
        prompt: @Sendable (LoginPrompt) async -> Void,
        pastedCode: AsyncStream<String>
    ) async throws -> (label: String, credential: AccountCredential) {
        let session = UUID()
        do {
            try await TypeSafeWeb.authorize(session)
            try Task.checkCancellation()
            return (ProviderKind.typesafe.displayName, .typeSafe(session))
        } catch {
            await WebSessionCleanup.remove(session)
            throw error
        }
    }
}

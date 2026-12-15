import StoreKit

/// Proof that this is the App Store (or TestFlight) app: the app transaction Apple signs for
/// every install. agentd hands it to Handy's push relay, which only forwards for the real app.
enum AppProof {
    @MainActor static func load() async -> Bool {
        guard Demo.screen == nil, Config.proof == nil,
              let t = try? await AppTransaction.shared, case .verified = t else { return false }
        Config.proof = t.jwsRepresentation
        return true
    }
}

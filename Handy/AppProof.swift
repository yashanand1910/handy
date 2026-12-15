import StoreKit

/// Proof that this is the App Store (or TestFlight) app: the app transaction Apple signs for
/// every install. agentd hands it to Handy's push relay, which only forwards for the real app.
enum AppProof {
    static func load() {
        // The demo and CI's screenshots never ask StoreKit (on a simulator it asks to sign in)
        guard Demo.screen == nil else { return }
        Task {
            if let t = try? await AppTransaction.shared, case .verified = t {
                Config.proof = t.jwsRepresentation
            }
        }
    }
}

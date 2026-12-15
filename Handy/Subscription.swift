import StoreKit
import SwiftUI

/// Handy is a subscription ($3.99 a month, the first week free) on the App Store. TestFlight
/// builds (and Xcode's) are free: they're the maintainer's and testers'. The demo is free too.
@MainActor @Observable
final class Subscription {
    static let shared = Subscription()
    static let product = "dev.yashanand.handy.monthly"

    enum Status { case unknown, active, inactive }
    private(set) var status = Subscription.testFlight ? Status.active : .unknown
    /// The current transaction, signed by Apple: agentd hands it to the push relay as proof.
    private(set) var proof: String?

    private init() {
        Task { await refresh() }
        Task {
            for await update in Transaction.updates {
                if case .verified(let t) = update { await t.finish() }
                await refresh()
            }
        }
    }

    /// TestFlight installs carry a sandbox receipt: known at once, even offline
    private static let testFlight = Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"

    func refresh() async {
        if Self.testFlight {
            status = .active
            return
        }
        if let app = try? await AppTransaction.shared, case .verified(let a) = app,
           a.environment == .sandbox || a.environment == .xcode {
            status = .active
            return
        }
        var found: String?
        for await result in Transaction.currentEntitlements {
            if case .verified(let t) = result, t.productID == Self.product, t.revocationDate == nil {
                found = result.jwsRepresentation
            }
        }
        proof = found
        Config.proof = found
        status = found == nil ? .inactive : .active
    }
}

/// Apple's subscription sheet, with what Handy does above it.
struct PaywallView: View {
    var body: some View {
        SubscriptionStoreView(productIDs: [Subscription.product]) {
            VStack(spacing: 14) {
                Image("Logo").resizable().frame(width: 88, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                Text("Handy").font(.largeTitle.weight(.bold))
                VStack(alignment: .leading, spacing: 10) {
                    Feature(icon: "bubble.left.and.text.bubble.right", text: "Chat with every session on all your machines")
                    Feature(icon: "bell.badge", text: "Alerts and Live Activities when an agent finishes or needs you")
                    Feature(icon: "plus.bubble", text: "Start sessions in any repo, with any model")
                    Feature(icon: "chart.bar", text: "Usage and limits at a glance, on the Lock Screen too")
                }
                .padding(.top, 4)
            }
            .padding()
        }
        .subscriptionStoreButtonLabel(.multiline)
        .storeButton(.visible, for: .restorePurchases)
        .subscriptionStorePolicyDestination(url: URL(string: "https://handy.yashanand.dev/privacy")!, for: .privacyPolicy)
        .subscriptionStorePolicyDestination(url: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!, for: .termsOfService)
        .onInAppPurchaseCompletion { _, _ in await Subscription.shared.refresh() }
    }
}

private struct Feature: View {
    let icon: String
    let text: String

    var body: some View {
        Label { Text(text).font(.callout) } icon: { Image(systemName: icon).foregroundStyle(.tint) }
    }
}

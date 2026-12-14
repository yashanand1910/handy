import SwiftUI

/// Every link the chat mentions, newest first: PRs, tickets and runs with their status on top,
/// the rest below. One tap from the chat's toolbar, so a status is a glance away mid-chat.
struct LinksSheet: View {
    let links: [URL]
    let host: Host
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let tracked = links.filter(LinkCache.tracked)
        let other = links.filter { !LinkCache.tracked($0) }
        NavigationStack {
            List {
                if !tracked.isEmpty { Section("Status") { rows(tracked) } }
                if !other.isEmpty { Section("Links") { rows(other) } }
            }
            .navigationTitle("Links")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
        }
        .environment(\.machine, host)
        .presentationDetents([.medium, .large])
    }

    private func rows(_ urls: [URL]) -> some View {
        ForEach(urls, id: \.self) { url in
            Link(destination: url) { LinkLabel(url: url) }.buttonStyle(.plain)
        }
    }
}

import SwiftUI

/// "Build N is ready": shown on Home once TestFlight has a newer build than this one.
struct UpdateBanner: View {
    let release: Release

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill").font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Build \(release.build) is ready").font(.subheadline.weight(.semibold))
                Text(release.notes.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-*# ")) } ?? "")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Update") { UIApplication.shared.open(URL(string: "itms-beta://")!) }
                .buttonStyle(.glassProminent)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// What changed since the build you last opened.
struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss
    let releases: [Release]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    ForEach(releases) { r in ReleaseEntry(release: r) }
                }
                .edgeMargin(.all)
            }
            .navigationTitle("What's new")
            .toolbar { Button("Done", systemImage: "checkmark") { dismiss() }.buttonStyle(.glassProminent) }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Every release, newest first.
struct ReleaseNotesView: View {
    @Environment(Store.self) private var store
    var title = "Release notes"

    var body: some View {
        List(store.releases) { r in
            ReleaseEntry(release: r).padding(.vertical, 6)
        }
        .overlay {
            if store.releases.isEmpty {
                ContentUnavailableView("No releases yet", systemImage: "shippingbox")
            }
        }
        .navigationTitle(title)
        .refreshable { await store.loadReleases() }
    }
}

struct ReleaseEntry: View {
    let release: Release

    private var date: Date? { ISO8601DateFormatter().date(from: release.date) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Build \(release.build)").font(.title3.bold())
                if release.build == Store.build {
                    Text("Installed").font(.caption.weight(.semibold)).foregroundStyle(.green)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .glassEffect(.regular.tint(.green.opacity(0.2)), in: Capsule())
                }
                Spacer()
                if let date { Text(date, format: .dateTime.month().day()).font(.caption).foregroundStyle(.secondary) }
            }
            RichText(text: release.notes, links: false)
        }
    }
}

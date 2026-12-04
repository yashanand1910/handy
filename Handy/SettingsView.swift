import SwiftUI

/// Machines (they appear by themselves), Jump in per machine, and the app's releases.
struct SettingsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.hosts) { host in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.name)
                                Text(host.url.replacingOccurrences(of: "https://", with: "")).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ReachBadge(link: store.link(host))
                        }
                    }
                } header: {
                    Text("Machines")
                } footer: {
                    Text("New machines show up by themselves once scripts/bootstrap sets them up.")
                }
                Section("Jump in") {
                    ForEach(store.hosts.filter(\.online)) { host in
                        // Pushed, not a second sheet: one over Settings waits for Settings to go
                        NavigationLink {
                            JumpSetupView(host: host)
                        } label: {
                            HStack {
                                Text("Handy \(host.name)").foregroundStyle(.primary)
                                Spacer()
                                Text(store.jumpReady.contains(host.name) ? "Set up" : "Not set up")
                                    .foregroundStyle(store.jumpReady.contains(host.name) ? .green : .secondary)
                                    .font(.callout)
                            }
                        }
                    }
                }
                Section("Handy") {
                    NavigationLink {
                        ReleaseNotesView()
                    } label: {
                        LabeledContent("Release notes", value: "Build \(Store.build)")
                    }
                    if store.update != nil {
                        Button("Update in TestFlight") { UIApplication.shared.open(URL(string: "itms-beta://")!) }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "checkmark") { dismiss() } }
            .refreshable { await store.discover() }
        }
    }
}

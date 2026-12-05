import SwiftUI

/// Machines (they appear by themselves), Jump in per machine, and the app's releases.
struct SettingsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "auto"
    @State private var infoHost: Host?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.hosts) { host in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.name)
                                // What it is, once it has said; until then, where it is
                                Text(store.infos[host.name]?.summary ?? host.url.replacingOccurrences(of: "https://", with: ""))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .contentTransition(.interpolate)
                            }
                            Spacer()
                            HStack(spacing: 6) {
                                ReachBadge(link: store.link(host), slow: store.slow(host))
                                if store.link(host) == .online, let ms = store.latency(host) {
                                    LatencyText(ms: ms, slow: store.slow(host)).font(.caption)
                                        .transition(.opacity)
                                }
                                MachineInfoButton(host: host, showing: $infoHost)
                            }
                            .animation(motion, value: store.latency(host) == nil)
                        }
                        .animation(motion, value: store.infos[host.name])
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
                    Picker("Appearance", selection: $appearance) {
                        Text("Automatic").tag("auto")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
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
            .sheet(item: $infoHost) { MachineInfoView(host: $0) }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "checkmark") { dismiss() } }
            .refreshable { await store.discover() }
        }
    }
}

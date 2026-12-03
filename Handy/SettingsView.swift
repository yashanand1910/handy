import SwiftUI

/// Machines appear on their own: every agentd lists them all (GET /machines).
struct SettingsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(store.hosts) { host in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(host.name)
                                Text(host.url).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "circle.fill").font(.caption2)
                                .foregroundStyle(store.offline(host) ? Color.secondary : .green)
                        }
                    }
                } header: {
                    Text("Machines")
                } footer: {
                    Text("New machines show up by themselves once scripts/bootstrap sets them up. Jump in runs the Shortcut \"Handy <name>\": Rootshell's Open Connection Profile for that machine, with Command set to the Shortcut Input.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .refreshable { await store.discover() }
        }
    }
}

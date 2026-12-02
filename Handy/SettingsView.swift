import SwiftUI

struct SettingsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = "https://"
    @State private var token = ""

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Form {
                Section("Machines") {
                    ForEach(store.hosts) { host in
                        VStack(alignment: .leading) {
                            Text(host.name)
                            Text(host.url).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { store.hosts.remove(atOffsets: $0) }
                }
                Section {
                    TextField("Name (beam)", text: $name)
                    TextField("URL", text: $url).keyboardType(.URL).textInputAutocapitalization(.never)
                    SecureField("Token (~/.config/agentd/token)", text: $token)
                    Button("Add") {
                        let host = Host(name: name, url: url.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")))
                        host.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.hosts.append(host)
                        name = ""; url = "https://"; token = ""
                    }
                    .disabled(name.isEmpty || token.isEmpty)
                } header: {
                    Text("Add machine")
                } footer: {
                    Text("Jump in runs the Shortcut \"Handy <name>\": Rootshell's Open Connection Profile for that machine, with Command set to the Shortcut Input.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

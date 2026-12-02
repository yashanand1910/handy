import SwiftUI

struct NewView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var hostID: UUID?
    @State private var repo = ""
    @State private var prompt = ""
    @State private var starting = false
    @State private var error: String?

    private var host: Host? { store.hosts.first { $0.id == hostID } ?? store.hosts.first }

    /// Repos with an open tmux window first, then the rest of ~/code.
    private var repos: [String] {
        guard let host, let state = store.states[host.id] else { return [] }
        let open = Set(state.windows.map(\.path))
        return state.repos.filter(open.contains) + state.repos.filter { !open.contains($0) }
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.hosts.count > 1 {
                    Picker("Machine", selection: $hostID) {
                        ForEach(store.hosts) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
                Picker("Repo", selection: $repo) {
                    ForEach(repos, id: \.self) { path in
                        Text(path.replacingOccurrences(of: #"^.*/code/"#, with: "", options: .regularExpression)).tag(path)
                    }
                }
                Section("Prompt") {
                    TextField("What should it do?", text: $prompt, axis: .vertical).lineLimit(4...12)
                }
                if let error { Text(error).foregroundStyle(.secondary) }
            }
            .navigationTitle("New session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if starting { ProgressView() } else {
                        Button("Start") { Task { await start() } }
                            .disabled(repo.isEmpty || prompt.isEmpty)
                    }
                }
            }
            .onAppear { if repo.isEmpty { repo = repos.first ?? "" } }
            .onChange(of: hostID) { repo = repos.first ?? "" }
        }
    }

    private func start() async {
        guard let host else { return }
        starting = true
        defer { starting = false }
        do {
            try await API(host: host).start(repo: repo, prompt: prompt)
            await store.refresh()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

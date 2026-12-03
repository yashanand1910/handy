import SwiftUI

/// New session: pick a project (any machine's repo under ~/code), see the sessions it already
/// has to continue one, or start a new one there.
struct NewView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    struct Repo: Identifiable, Hashable {
        let host: Host
        let path: String
        let open: Bool     // has a tmux window
        let sessions: Int  // running sessions
        var id: String { host.name + path }
        var name: String { (path as NSString).lastPathComponent }
        var relative: String { path.replacingOccurrences(of: #"^.*/code/"#, with: "", options: .regularExpression) }
    }

    private var repos: [Repo] {
        var out: [Repo] = []
        for host in store.hosts where host.online {
            guard let s = store.states[host.name] else { continue }
            let open = Set(s.windows.map(\.path))
            for path in s.repos {
                out.append(Repo(host: host, path: path, open: open.contains(path),
                                sessions: s.sessions.filter { $0.cwd == path }.count))
            }
        }
        let q = search.lowercased()
        return out
            .filter { q.isEmpty || $0.relative.lowercased().contains(q) }
            .sorted { ($0.sessions, $0.open ? 1 : 0, $1.relative) > ($1.sessions, $1.open ? 1 : 0, $0.relative) }
    }

    var body: some View {
        NavigationStack {
            List(repos) { repo in
                NavigationLink(value: repo) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(repo.name)
                            Text(repo.relative).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if repo.sessions > 0 {
                            Text("\(repo.sessions) running").font(.caption).foregroundStyle(.tint)
                        }
                        if store.hosts.filter(\.online).count > 1 { MachineChip(host: repo.host) }
                    }
                }
            }
            .searchable(text: $search, prompt: "Projects")
            .navigationTitle("New session")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Repo.self) { ProjectView(repo: $0) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
            }
        }
    }
}

/// One project: its sessions (running first) to continue, and a box to start a new one.
struct ProjectView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let repo: NewView.Repo
    @State private var past: [Past] = []
    @State private var prompt = ""
    @State private var typing = false
    @State private var starting = false
    @State private var error: String?

    private var running: [Agent] { store.states[repo.host.name]?.sessions.filter { $0.cwd == repo.path } ?? [] }

    var body: some View {
        List {
            if !running.isEmpty || !past.isEmpty {
                Section("Continue") {
                    ForEach(running) { a in
                        Button {
                            open(Route(host: repo.host, id: a.id, title: a.name))
                        } label: {
                            AgentRow(agent: a, unread: store.unread(a)).foregroundStyle(.primary)
                        }
                    }
                    ForEach(past.filter { p in !running.contains { $0.id == p.id } }) { p in
                        Button {
                            open(Route(host: repo.host, id: p.id, title: p.title))
                        } label: {
                            PastRow(past: p, host: repo.host).foregroundStyle(.primary)
                        }
                    }
                }
            }
            if let error {
                Text(error).foregroundStyle(.red).font(.callout)
            }
        }
        .navigationTitle(repo.name)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            HStack(alignment: .bottom, spacing: 8) {
                MarkdownEditor(text: $prompt, focused: $typing)
                    .overlay(alignment: .topLeading) {
                        if prompt.isEmpty {
                            Text("New session in \(repo.name)").foregroundStyle(.tertiary)
                                .padding(.horizontal, 6).padding(.vertical, 8).allowsHitTesting(false)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 2)
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                Button {
                    Task { await start() }
                } label: {
                    Group {
                        if starting { ProgressView() } else { Image(systemName: "arrow.up") }
                    }
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || starting)
            }
            .padding(.horizontal).padding(.bottom, 8)
        }
        .task { past = await store.history(cwd: repo.path, on: repo.host).map(\.1) }
    }

    private func open(_ r: Route) {
        store.opening = r
        dismiss()
    }

    private func start() async {
        starting = true
        defer { starting = false }
        do {
            try await API(host: repo.host).start(repo: repo.path, prompt: prompt)
            prompt = ""
            await store.refresh()
            // The new session is the newest one in this project.
            if let a = running.max(by: { ($0.updated ?? 0) < ($1.updated ?? 0) }) {
                open(Route(host: repo.host, id: a.id, title: a.name))
            } else {
                dismiss()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

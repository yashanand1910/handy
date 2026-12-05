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
    @State private var typing = false
    @State private var starting = false
    @State private var photos: [Photo] = []
    @State private var error: String?
    @State private var models: [Model] = []
    /// The model new sessions start on; remembered across sessions
    @AppStorage("model") private var model = "default"

    /// Starting needs the machine healthy, like sending
    private var online: Bool { store.link(repo.host) == .online }
    /// What you're typing, kept like a chat's draft: across going back and relaunching
    private var prompt: Binding<String> {
        Binding(get: { store.drafts["new:" + repo.id] ?? "" },
                set: { store.drafts["new:" + repo.id] = $0.isEmpty ? nil : $0 })
    }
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
            VStack(alignment: .leading, spacing: gutter) {
                modelMenu
                ReplyBox(text: prompt, focused: $typing, placeholder: "New session in \(repo.name)",
                         enabled: online && !message.isEmpty && photos.uploaded && !starting,
                         label: "Start", photos: $photos, host: repo.host, action: { Task { await start() } }) {
                    if starting { ProgressView() } else { Image(systemName: online ? "arrow.up" : "lock.fill") }
                }
            }
            .padding(.horizontal).padding(.bottom, 8)
        }
        .task { past = await store.history(cwd: repo.path, on: repo.host).map(\.1) }
        .task { models = (try? await API(host: repo.host).models()) ?? [] }
    }

    /// Which model the session starts on: the current ones up top, older versions tucked away.
    private var modelMenu: some View {
        let current = models.first { $0.value == model }
        return Menu {
            Picker("Model", selection: $model) {
                ForEach(models.filter(\.isAlias)) { m in
                    Text(m.name).tag(m.value)
                }
            }
            let older = models.filter { !$0.isAlias }
            if !older.isEmpty {
                Menu("Older versions") {
                    Picker("Older versions", selection: $model) {
                        ForEach(older) { m in Text(m.name).tag(m.value) }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                Text(current.map { $0.value == "default" && !$0.description.isEmpty ? "Default · \($0.description)" : $0.name } ?? "Default")
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .disabled(models.isEmpty)
        .accessibilityLabel("Model")
    }

    private func open(_ r: Route) {
        store.opening = r
        dismiss()
    }

    /// What you typed, then the photos' paths
    private var message: String {
        [prompt.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines), photos.paths].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func start() async {
        starting = true
        defer { starting = false }
        do {
            let title = message
            let id = try await API(host: repo.host).start(repo: repo.path, prompt: title, model: model)
            prompt.wrappedValue = ""
            photos = []
            await store.refresh()
            // Without an id, guessing would open some other busy session: show the list instead.
            if let id {
                open(Route(host: repo.host, id: id, title: running.first { $0.id == id }?.name ?? title))
            } else {
                dismiss()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

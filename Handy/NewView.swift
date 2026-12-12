import SwiftUI

/// New session: pick a project (any machine's repo under ~/code), see the sessions it already
/// has to continue one, or start a new one there. The pills show one machine's projects; any
/// GitHub repo not on it yet clones into ~/code (yours at the top, others' under their owner)
/// and opens once it's there.
struct NewView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    /// The machine whose projects are shown (tap its pill); nil shows every machine's.
    @State private var machine: String?
    @State private var path: [Repo] = []
    @State private var github: [GithubRepo] = []
    /// A clone to open once it's done: machine name and path under ~/code
    @State private var awaiting: (host: String, relative: String)?
    @State private var error: String?

    /// Starts on Home's machine, if one is picked there.
    init(machine: String? = nil) { _machine = State(initialValue: machine) }

    struct Repo: Identifiable, Hashable {
        let host: Host
        let path: String
        let open: Bool     // has a tmux window
        let sessions: Int  // running sessions
        var id: String { host.name + path }
        var name: String { (path as NSString).lastPathComponent }
        var relative: String { codeRelative(path) }
    }

    private var online: [Host] { store.hostsByUse.filter(\.online) }
    /// The machines shown: the picked one, or every online one.
    private var shown: [Host] { online.filter { machine == nil || $0.name == machine } }

    /// Every project on the shown machines.
    private var all: [Repo] {
        var out: [Repo] = []
        for host in shown {
            guard let s = store.states[host.name] else { continue }
            let open = Set(s.windows.map(\.path))
            for path in s.repos {
                out.append(Repo(host: host, path: path, open: open.contains(path),
                                sessions: s.sessions.filter { $0.cwd == path }.count))
            }
        }
        return out
    }

    private var repos: [Repo] {
        let q = search.lowercased()
        return all
            .filter { q.isEmpty || $0.relative.lowercased().contains(q) }
            .sorted { ($0.sessions, $0.open ? 1 : 0, $1.relative) > ($1.sessions, $1.open ? 1 : 0, $0.relative) }
    }

    /// The shown machines that don't have a GitHub repo yet.
    private func missing(_ repo: GithubRepo) -> [Host] {
        shown.filter { h in !(store.states[h.name]?.repos ?? []).contains { codeRelative($0) == repo.relative } }
    }

    /// GitHub repos some shown machine doesn't have: the ten pushed last, or every match.
    private var clonable: [GithubRepo] {
        let q = search.lowercased()
        let out = github.filter { r in
            (q.isEmpty || r.name.lowercased().contains(q) || r.description.lowercased().contains(q)) && !missing(r).isEmpty
        }
        return Array(out.prefix(q.isEmpty ? 10 : 50))
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    ForEach(repos) { repo in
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
                                if machine == nil && online.count > 1 { MachineChip(host: repo.host) }
                                // Straight into a shell there, no session; borderless so the row's link doesn't fire too
                                Button("Jump in", systemImage: "terminal") { store.jump(to: repo.path, on: repo.host) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .padding(.leading, 4)
                            }
                        }
                    }
                } header: {
                    // Glass in a header, not a row: a cell clips its shadow (see Home)
                    if online.count > 1 {
                        MachineStrip(hosts: online, selected: $machine)
                            .font(.body).foregroundStyle(.primary).textCase(nil)
                            .padding(.bottom, 4)
                            .listRowInsets(EdgeInsets())
                    }
                }
                if !clonable.isEmpty {
                    Section {
                        ForEach(clonable) { repo in cloneRow(repo) }
                    } header: {
                        Text("Clone from GitHub")
                    } footer: {
                        if search.isEmpty && github.count > clonable.count {
                            Text("Search to find any of your \(github.count) repos.")
                        }
                    }
                }
                if repos.isEmpty && clonable.isEmpty && !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .animation(motion, value: repos.map(\.id))
            .animation(motion, value: clonable.map(\.id))
            .searchable(text: $search, prompt: "Projects and GitHub repos")
            .navigationTitle("New session")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Repo.self) { ProjectView(repo: $0) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
            }
            // A clone you started is done: on to its project
            .onChange(of: all.map(\.id)) {
                guard let a = awaiting, let repo = all.first(where: { $0.host.name == a.host && $0.relative == a.relative }) else { return }
                awaiting = nil
                if path.isEmpty { path = [repo] }
            }
            .alert("Couldn't clone", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: {
                Text(error ?? "")
            }
            .task { await loadGithub() }
        }
    }

    /// A GitHub repo to clone: tap clones it to the shown machine that lacks it, or, with
    /// several, to the one you pick.
    @ViewBuilder private func cloneRow(_ repo: GithubRepo) -> some View {
        let targets = missing(repo)
        if targets.count == 1, let host = targets.first {
            Button { clone(repo, on: host) } label: { CloneRow(repo: repo, targets: targets) }
                .tint(.primary) // reads like the projects above; only its arrow is the accent
        } else {
            Menu {
                Section("Clone to") {
                    ForEach(targets) { host in
                        Button(host.name, systemImage: "desktopcomputer") { clone(repo, on: host) }
                    }
                }
            } label: {
                CloneRow(repo: repo, targets: targets)
            }
            .tint(.primary)
        }
    }

    private func clone(_ repo: GithubRepo, on host: Host) {
        guard !store.isCloning(repo.name, on: host) else { return }
        awaiting = (host.name, repo.relative)
        Task {
            do {
                try await store.clone(repo.name, on: host)
            } catch {
                awaiting = nil
                self.error = error.localizedDescription
            }
        }
    }

    /// From the picked machine, else any online one: they all see the same account.
    private func loadGithub() async {
        if Demo.screen != nil { github = Demo.github; return }
        for host in shown + online {
            if let list = try? await API(host: host).githubRepos() {
                withAnimation(motion) { github = list }
                return
            }
        }
    }
}

/// A GitHub repo in New session: its name, where it goes, and how its clone is going.
private struct CloneRow: View {
    @Environment(Store.self) private var store
    let repo: GithubRepo
    let targets: [Host]

    private var cloning: [Host] { targets.filter { store.isCloning(repo.name, on: $0) } }
    private var failed: String? { targets.lazy.compactMap { store.cloneError(repo.name, on: $0) }.first }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: repo.private ? "lock" : "book.closed")
                .font(.subheadline).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text((repo.name as NSString).lastPathComponent).foregroundStyle(.primary)
                Group {
                    if !cloning.isEmpty {
                        Text("Cloning to ~/code/\(repo.relative) on \(cloning.map(\.name).joined(separator: ", "))…")
                    } else if let failed {
                        Text(failed).foregroundStyle(.red)
                    } else {
                        Text(repo.description.isEmpty ? repo.name : "\(repo.name) · \(repo.description)")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .contentTransition(.opacity)
            }
            Spacer()
            ZStack {
                if cloning.isEmpty {
                    Image(systemName: failed == nil ? "arrow.down.circle" : "arrow.clockwise.circle")
                        .foregroundStyle(Color.accentColor)
                        .transition(.scale.combined(with: .opacity))
                } else {
                    ProgressView().transition(.scale.combined(with: .opacity))
                }
            }
            .frame(width: 24)
        }
        .contentShape(Rectangle())
        .animation(motion, value: cloning.map(\.name))
        .animation(motion, value: failed)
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

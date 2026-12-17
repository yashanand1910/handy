import SwiftUI

/// Where a chat opens: a session on a machine. A closed session has no live Agent, so the
/// route carries its title.
struct Route: Hashable {
    let host: Host
    let id: String
    var title: String?
    /// Inside the session: nil is its threads (SessionView), "" its activity (every step and
    /// note, the chat as it is without threads), anything else that thread
    var thread: String? = nil

    // The same session is the same route, whatever its title says by now: the iPad sidebar
    // highlights the open chat by this
    static func == (a: Route, b: Route) -> Bool { a.host.name == b.host.name && a.id == b.id && a.thread == b.thread }
    func hash(into h: inout Hasher) {
        h.combine(host.name)
        h.combine(id)
        h.combine(thread)
    }

    /// The session itself (its threads)
    var session: Route { Route(host: host, id: id, title: title) }
    func inThread(_ t: String) -> Route { Route(host: host, id: id, title: title, thread: t) }

    /// Where a route inside a session goes.
    @MainActor @ViewBuilder static func destination(_ r: Route) -> some View {
        if r.thread == nil { SessionView(route: r) } else { ChatView(route: r) }
    }
}

/// Home: running sessions grouped by project, each tagged with its machine; then recent
/// closed ones, which reopen (and resume when you reply). On iPad, a sidebar beside the open
/// chat; it starts shown, even in portrait, beside a quiet blank until you pick a session.
struct AgentsView: View {
    @Environment(Store.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var path: [Route] = []
    /// What's open inside the iPad's session (a thread, its activity)
    @State private var detailPath: [Route] = []
    /// The open chat, on iPad
    @State private var selected: Route? = Demo.screen == "split" ? Route(host: Demo.host, id: "s1") : nil
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var showNewMachine = false
    @State private var showWhatsNew = false
    /// Op cards whose steps are open
    @State private var openSteps: Set<String> = []
    @State private var recent: [(Host, Past)] = []
    /// The machine whose sessions are shown (tap its pill); nil shows every machine's.
    @State private var machine: String?

    /// A project on a machine, with its running sessions, most recently active first.
    private struct Project: Identifiable {
        let host: Host
        let cwd: String
        var agents: [Agent]
        var id: String { host.name + cwd }
        var updated: Int { agents.map { $0.updated ?? 0 }.max() ?? 0 }
    }

    private var projects: [Project] {
        var byID: [String: Project] = [:]
        for host in store.hosts {
            for a in store.states[host.name]?.sessions ?? [] where (machine == nil || machine == host.name) && !store.closing.contains(a.id) {
                byID[host.name + a.cwd, default: Project(host: host, cwd: a.cwd, agents: [])].agents.append(a)
            }
        }
        return byID.values.sorted { $0.updated > $1.updated }
    }

    /// Every running session and every one being closed, on every machine.
    private var sessionKey: [String] {
        (store.states.values.flatMap { $0.sessions.map(\.id) } + store.closing).sorted()
    }

    private var closed: [(Host, Past)] {
        // Recent is what isn't running right now, by the live state (history can lag a moment
        // behind: a session you just reopened was in both lists until it caught up)
        let live = Set(store.states.values.flatMap { $0.sessions.map(\.id) }).subtracting(store.closing)
        return Array(recent.filter { !live.contains($0.1.id) && (machine == nil || machine == $0.0.name) }.prefix(12))
    }

    var body: some View {
        @Bindable var store = store
        // Here, not on the list: on iPad the list can be hidden (portrait), and ⌘N still opens
        navigation
            .sheet(isPresented: $store.showNew) { NewView(machine: machine) }
            .sheet(isPresented: $store.showSettings) { SettingsView() }
            .sheet(isPresented: $showWhatsNew) { WhatsNewView(releases: store.releases) }
            .sheet(isPresented: $showNewMachine) { NewMachineView() }
            .sheet(isPresented: $store.showModels, onDismiss: { store.modelsFocus = nil }) {
                ModelsView(focus: store.modelsFocus)
            }
    }

    @ViewBuilder private var navigation: some View {
        if sizeClass == .regular {
            NavigationSplitView(columnVisibility: $columns) {
                home
            } detail: {
                NavigationStack(path: $detailPath) {
                    if let selected {
                        SessionView(route: selected).id(selected)
                            .navigationDestination(for: Route.self) { Route.destination($0) }
                    } else {
                        Text("Choose a session to open it here")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .onChange(of: store.opening) {
                if let r = store.opening {
                    store.showNew = false
                    selected = r.session
                    detailPath = r.thread == nil ? [] : [r]
                    store.opening = nil
                }
            }
            // The open chat was closed: back to the blank, with the list beside it
            .onChange(of: store.closing) {
                if let s = selected, store.closing.contains(s.id) {
                    selected = nil
                    withAnimation { columns = .all }
                }
            }
        } else {
            NavigationStack(path: $path) {
                home
                    .navigationDestination(for: Route.self) { Route.destination($0) }
            }
            .onChange(of: store.opening) {
                if let r = store.opening {
                    store.showNew = false
                    path = r.thread == nil ? [r] : [r.session, r]
                    store.opening = nil
                }
            }
        }
    }

    /// A session's row. iPhone: pushes its chat. iPad: opens it beside the list, and the open
    /// one keeps one highlight. (The list's own selection changes colour with focus: grey
    /// while pressed, blue, then grey again once the chat takes focus.)
    @ViewBuilder private func link<Label: View>(_ route: Route, @ViewBuilder label: () -> Label) -> some View {
        if sizeClass == .regular {
            Button {
                selected = route
            } label: {
                // The whole row, its padding too
                label()
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets())
            .listRowBackground(selected == route ? Color.accentColor.opacity(0.15) : nil)
        } else {
            NavigationLink(value: route, label: label)
        }
    }

    /// The list of sessions.
    private var home: some View {
        List {
            // No title: Claude usage sits at the top instead
            // Glass over the list's background, as a header: a list cell cuts off the glass's
            // shadow square at its bounds (grey blocks in light mode); a header doesn't
            Section {
            } header: {
                VStack(alignment: .leading, spacing: 12) {
                    UsageCard()
                    if !store.hosts.isEmpty {
                        MachineStrip(hosts: store.hostsByUse, selected: $machine) { showNewMachine = true }
                    }
                }
                // A header's own type and colour don't apply here
                .font(.body).foregroundStyle(.primary).textCase(nil)
                .padding(.top, 8).padding(.bottom, 4)
                .listRowInsets(EdgeInsets())
            }
            if !store.ops.isEmpty {
                Section {
                    ForEach(store.ops) { item in
                        OpCard(item: item, expanded: Binding(get: { openSteps.contains(item.op.id) },
                                                             set: { if $0 { openSteps.insert(item.op.id) } else { openSteps.remove(item.op.id) } }))
                        if openSteps.contains(item.op.id) {
                            OpSteps(op: item.op).listRowSeparator(.hidden, edges: .top)
                        }
                    }
                }
            }
            if !store.jumpReady && !store.hosts.isEmpty && store.hosts.contains(where: { store.has($0, "jump") }) {
                JumpSetupCard()
            }
            SetupCards()
            if store.hosts.isEmpty {
                ContentUnavailableView {
                    ProgressView()
                } description: {
                    Text("Finding your machines")
                }
            } else if projects.isEmpty && closed.isEmpty {
                ContentUnavailableView("No sessions", systemImage: "bubble.left.and.text.bubble.right",
                                       description: Text("Start one with the compose button."))
            }
            ForEach(projects) { project in
                Section {
                    ForEach(project.agents) { agent in
                        link(Route(host: project.host, id: agent.id, title: agent.name)) {
                            AgentRow(agent: agent, unread: store.unread(agent))
                                .environment(\.machine, project.host) // its link chips' icons and statuses
                        }
                        // Swipe right to jump in, left (all the way) to close: the row goes
                        // at once and shows up under Recent, while agentd closes it
                        .swipeActions(edge: .leading) {
                            if agent.attach != nil {
                                Button("Jump in", systemImage: "terminal") { store.jump(agent, on: project.host) }
                                    .tint(.indigo)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button("Close", systemImage: "xmark.circle", role: .destructive) {
                                withAnimation { store.close(agent.id, on: project.host) }
                            }
                        }
                    }
                } header: {
                    ProjectHeader(name: (project.cwd as NSString).lastPathComponent, host: project.host)
                }
            }
            if !closed.isEmpty {
                Section("Recent") {
                    ForEach(closed, id: \.1.id) { host, past in
                        link(Route(host: host, id: past.id, title: past.title)) {
                            PastRow(past: past, host: host)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        // Like the chat: the list blurs away under the bar (the iPad sidebar too)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .navigationTitle("Sessions") // the back button's label; not shown here
        .navigationBarTitleDisplayMode(.inline) // no large title...
        .toolbar(removing: .title)              // ...and no small one
        .toolbar {
            ToolbarItemGroup(placement: .topBarLeading) {
                Button("Settings", systemImage: "gearshape") { store.showSettings = true }
                Button("What's new", systemImage: "sparkles") { showWhatsNew = true }
                    .disabled(store.releases.isEmpty)
                Button("Models", systemImage: "chart.bar.xaxis") { store.showModels = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("New session", systemImage: "square.and.pencil") { store.showNew = true }
                    .disabled(!store.hosts.contains(where: \.online))
            }
        }
        .safeAreaInset(edge: .top) {
            VStack(spacing: gutter) {
                if let update = store.update {
                    UpdateBanner(release: update).transition(.move(edge: .top).combined(with: .opacity))
                }
                // A new model near the top: the newest one (dismissing it shows the next)
                if let id = store.modelAlerts.first, let model = store.model(id) {
                    ModelAlertCard(model: model).id(id).environment(\.machine, store.hosts.first(where: \.online)).transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .edgeMargin()
        }
        .animation(.spring(duration: 0.4), value: store.update)
        .animation(.spring(duration: 0.4), value: store.modelAlerts)
        .refreshable {
            await store.refresh()
            recent = await store.history(limit: 20)
        }
        // Every session that opens, closes or starts closing reloads Recent (keyed on projects
        // alone, closing one of several in a repo never did, so it only showed after a refresh)
        .task(id: sessionKey) {
            let list = await store.history(limit: 20)
            withAnimation(motion) { recent = list }
        }
        .animation(.default, value: store.states)
        .animation(.snappy, value: selected)
    }
}

struct ProjectHeader: View {
    let name: String
    let host: Host

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder").font(.caption)
            Text(name)
            Spacer()
            MachineChip(host: host)
        }
        .textCase(nil)
    }
}

/// A machine's name with its connection dot.
struct MachineChip: View {
    @Environment(Store.self) private var store
    let host: Host

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(store.dot(host))
            Text(host.name)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Color(.tertiarySystemFill), in: Capsule())
    }
}

/// Every machine at a glance, most recently used first: its name, a status dot (the colour
/// says it all), and a small glyph when its config is out of sync. Tap one to show only its
/// things, again to show all. On Home (onNew set) a long press opens its menu (Update,
/// Publish images, Terminate, and how its config stands), and the last pill spawns a new
/// machine.
struct MachineStrip: View {
    @Environment(Store.self) private var store
    let hosts: [Host]
    @Binding var selected: String?
    /// The + pill and the machines' menus: Home only
    var onNew: (() -> Void)? = nil
    @State private var terminating: Instance? = nil
    @State private var publishing: Host? = nil
    @State private var error: String? = nil

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(hosts) { host in
                    let on = selected == host.name
                    Group {
                        if onNew != nil {
                            // A Menu with a primary action: tap selects, long-press opens the menu. A
                            // Button's .contextMenu never opened here (a long-press only grew the glass)
                            Menu {
                                menu(host)
                            } label: {
                                MachinePill(host: host, on: on)
                            } primaryAction: {
                                select(host)
                            }
                            .menuStyle(.button)
                        } else {
                            Button { select(host) } label: { MachinePill(host: host, on: on) }
                        }
                    }
                    .buttonStyle(.plain)
                    .glassEffect(on ? Glass.regular.tint(.accentColor).interactive() : Glass.regular.interactive(), in: Capsule())
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                if let onNew, hosts.contains(where: { store.has($0, "spawn") }) {
                    Button(action: onNew) {
                        Image(systemName: "plus").font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(Glass.regular.interactive(), in: Capsule())
                    .accessibilityLabel("New machine")
                    .disabled(store.driver() == nil)
                }
            }
            .padding(.vertical, 4)
            // The most recently used machine slides to the front
            .animation(motion, value: hosts.map(\.name))
        }
        // Lined up with the cards below; pills scroll on past the edge instead of clipping
        .scrollClipDisabled()
        .confirmationDialog("Terminate \(terminating?.name ?? "")?", isPresented: Binding(get: { terminating != nil }, set: { if !$0 { terminating = nil } }),
                            titleVisibility: .visible, presenting: terminating) { inst in
            Button("Terminate \(inst.name)", role: .destructive) {
                Task {
                    do { try await store.terminate(inst.name) } catch { self.error = error.localizedDescription }
                }
            }
        } message: { inst in
            Text("\(inst.type) in \(inst.region). Nukes its keys and tooling, then terminates the instance and deletes its disk.")
        }
        .confirmationDialog("Publish images from \(publishing?.name ?? "")?", isPresented: Binding(get: { publishing != nil }, set: { if !$0 { publishing = nil } }),
                            titleVisibility: .visible, presenting: publishing) { host in
            Button("Publish") { run(host, "image") }
        } message: { host in
            Text("Runs ./publish on \(host.name): pushes its config, updates it, then builds and pushes the dev and dev-private images new machines start from. Stops if it has uncommitted changes.")
        }
        .alert("Couldn't start", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: {
            Text(error ?? "")
        }
    }

    private func select(_ host: Host) {
        withAnimation(.snappy) { selected = selected == host.name ? nil : host.name }
    }

    @ViewBuilder private func menu(_ host: Host) -> some View {
        if host.online && store.has(host, "update") {
            // How its config stands, over what brings it up to date (an older agentd doesn't say)
            if let config = store.states[host.name]?.config {
                Section(config.summary) { updates(host) }
            } else {
                updates(host)
            }
        }
        if let inst = store.instance(host.name) {
            Section("\(inst.type) · \(inst.region)") {
                // A machine can't terminate itself: another one runs it
                if store.driver(except: host.name) != nil {
                    Button("Terminate…", systemImage: "trash", role: .destructive) { terminating = inst }
                }
            }
        }
    }

    @ViewBuilder private func updates(_ host: Host) -> some View {
        // Update: its ./update (pull the config, apply it). Publish images: its ./publish.
        // Off while either runs there; Update when nothing would come in, Publish when
        // uncommitted files would stop its ./push. An older agentd doesn't say: both stay on
        let state = store.states[host.name]
        let busy = (state?.ops ?? []).contains { $0.running && ($0.kind == "update" || $0.kind == "image") }
        Button("Update", systemImage: "arrow.down.circle") { run(host, "machine") }
            .disabled(busy || state?.config?.incoming == false)
        Button("Publish images…", systemImage: "shippingbox") { publishing = host }
            .disabled(busy || (state?.config?.changed ?? 0) > 0)
    }
}

/// A machine's pill: its name, its dot, and (online, out of sync) its config glyph.
struct MachinePill: View {
    @Environment(Store.self) private var store
    let host: Host
    let on: Bool

    private var config: String? { host.online ? store.states[host.name]?.config?.symbol : nil }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "desktopcomputer").font(.caption)
            Text(host.name).font(.subheadline.weight(on ? .semibold : .medium))
            ReachBadge(link: store.link(host), word: false, slow: store.slow(host))
            if let config {
                Image(systemName: config)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(on ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel(store.states[host.name]?.config?.summary ?? "")
            }
            if let load = store.loads[host.name], store.link(host) == .online {
                LoadBars(load: load).transition(.opacity)
            }
        }
        .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .contentShape(Capsule())
        .animation(motion, value: config)
        .animation(motion, value: store.loads[host.name] == nil)
    }
}

extension MachineStrip {
    private func run(_ host: Host, _ kind: String) {
        Task {
            do { try await store.update(host, kind: kind) } catch { self.error = error.localizedDescription }
        }
    }
}

/// A machine's connection: a dot that's green when live, and a word when it isn't (unless
/// word is off, where the colour alone does).
struct ReachBadge: View {
    let link: Reach
    var word = true
    /// Online but slow (high latency): the dot turns orange.
    var slow = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(slow && link == .online ? .orange : link.color)
                .symbolEffect(.pulse, isActive: link == .connecting)
            if word && link != .online {
                Text(link.label).foregroundStyle(link.color)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        .font(.caption2.weight(.medium))
        .textCase(nil)
        .animation(.easeInOut(duration: 0.25), value: link)
        .animation(.easeInOut(duration: 0.25), value: slow)
    }
}

struct AgentRow: View {
    let agent: Agent
    var unread = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if unread {
                    Circle().fill(.tint).frame(width: 8, height: 8).transition(.scale)
                }
                Text(agent.name).font(.body.weight(unread ? .semibold : .regular)).lineLimit(1)
                Spacer()
                // The status keeps its width and the name truncates: a long (bold, when unread)
                // name used to squeeze the status until it wrapped and shifted the row
                if let blocked = agent.blocked {
                    BlockedStatus(blocked: blocked).lineLimit(1).layoutPriority(1)
                } else {
                    StatusText(status: agent.needsYou ? "waiting" : agent.inBackground ? "background" : agent.status, since: agent.since)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            HStack(spacing: 6) {
                if agent.busy, let activity = agent.activity {
                    Text(activity).lineLimit(1)
                } else if let blocked = agent.blocked {
                    Text(blocked.reason).lineLimit(1) // why, and what happens next
                } else if let asks = agent.asks {
                    Text(asks).lineLimit(1) // what it asks you
                } else if agent.inBackground, let task = agent.background?.last {
                    Text(task).lineLimit(1) // what it waits on
                } else if let updated = agent.updated {
                    Text(Date(timeIntervalSince1970: TimeInterval(updated)), format: .relative(presentation: .named))
                }
                if agent.total > 0 {
                    Text("· \(agent.done)/\(agent.total)").monospacedDigit()
                }
                let links = (agent.links ?? []).compactMap(URL.init(string:))
                if !links.isEmpty {
                    Spacer(minLength: 8)
                    // Straight to its ticket or PR; the rest of the row opens the chat
                    LinkCluster(links: links).transition(.opacity)
                }
            }
            .animation(.smooth(duration: 0.35), value: agent.links)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct PastRow: View {
    let past: Past
    let host: Host

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(past.title.isEmpty ? "Untitled" : past.title).lineLimit(1)
            HStack(spacing: 4) {
                Text(past.repo)
                Text("·")
                Text(host.name)
                Text("·")
                Text(Date(timeIntervalSince1970: TimeInterval(past.updated)), format: .relative(presentation: .named))
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// A blocked session's status: paused, with the time left until its limit resets (counting
/// down by itself, drawn by the system); once it has reset, that it can go on.
struct BlockedStatus: View {
    let blocked: Blocked

    var body: some View {
        // Redrawn at the reset, so "Paused" turns into "Can resume" with nobody asking
        TimelineView(.explicit([blocked.resets].compactMap { $0 })) { context in
            let locked = blocked.locked(at: context.date)
            HStack(spacing: 6) {
                Image(systemName: locked ? TaskState.paused.symbol : "play.circle")
                Text(locked ? "Paused" : "Can resume")
                if locked, let resets = blocked.resets {
                    Text(resets, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                        .frame(maxWidth: 64, alignment: .trailing)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(locked ? TaskState.paused.color : TaskState.active.color)
            .contentTransition(.interpolate)
        }
    }
}

extension Blocked {
    /// What stopped it and what happens next, in a line: "Claude's 5-hour limit · continues by itself"
    var reason: String {
        guard locked() else { return message + " · reset" }
        if resetsAt == nil { return message + " · switch model or retry" }
        return message + (autoResume ? " · continues by itself" : " · auto-resume off")
    }
}

struct StatusText: View {
    let status: String
    /// Since when (unix seconds), for the elapsed time beside it
    var since: Int? = nil

    var body: some View {
        // Icon and text, not a Label: a List starts a row's separator at a Label's text
        switch status {
        case "waiting":
            item("Needs you", TaskState.attention.symbol)
                .font(.caption.weight(.semibold)).foregroundStyle(TaskState.attention.color)
        case "working":
            item("Working", "ellipsis")
                .font(.caption).foregroundStyle(TaskState.active.color)
                .symbolEffect(.variableColor.iterative)
        case "background":
            item("Background", "hourglass")
                .font(.caption).foregroundStyle(TaskState.active.color)
        default:
            EmptyView()
        }
    }

    private func item(_ text: String, _ symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(text)
            if let since { Elapsed(since: since) }
        }
    }
}

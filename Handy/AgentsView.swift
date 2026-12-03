import SwiftUI

struct AgentsView: View {
    @Environment(Store.self) private var store
    @State private var showNew = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                if store.hosts.isEmpty {
                    ContentUnavailableView {
                        ProgressView()
                    } description: {
                        Text("Finding your machines")
                    }
                }
                ForEach(store.hosts) { host in
                    Section {
                        if !host.online {
                            Text("Offline").foregroundStyle(.tertiary)
                        } else if let state = store.states[host.name] {
                            if state.sessions.isEmpty {
                                Text("Nothing running. All quiet.").foregroundStyle(.secondary)
                            }
                            ForEach(state.sessions) { agent in
                                NavigationLink(value: Route(host: host, agent: agent)) {
                                    AgentRow(agent: agent, unread: store.unread(agent))
                                }
                                .swipeActions {
                                    Button("Jump in") { store.jump(agent, on: host) }.tint(.indigo)
                                }
                            }
                        } else {
                            ProgressView()
                        }
                    } header: {
                        HStack(spacing: 6) {
                            Text(host.name)
                            ReachBadge(link: store.link(host))
                        }
                    }
                    .opacity(store.link(host) == .online || store.link(host) == .connecting ? 1 : 0.6)
                }
            }
            .navigationTitle("Handy")
            .navigationDestination(for: Route.self) { ChatView(host: $0.host, agentID: $0.agent.id) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New", systemImage: "plus") { showNew = true }.disabled(!store.hosts.contains(where: \.online))
                }
            }
            .sheet(isPresented: $showNew) { NewView() }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .refreshable { await store.refresh() }
            .task(id: store.hosts) { await LiveActivity.register(store.hosts.filter(\.online)) }
            .animation(.default, value: store.states)
        }
    }
}

struct Route: Hashable {
    let host: Host
    let agent: Agent
}

/// A machine's connection: a dot that's green when live, and a word when it isn't.
struct ReachBadge: View {
    let link: Reach

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(link.color)
                .symbolEffect(.pulse, isActive: link == .connecting)
            if link != .online {
                Text(link.label).foregroundStyle(link.color)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        .font(.caption2.weight(.medium))
        .textCase(nil)
        .animation(.easeInOut(duration: 0.25), value: link)
    }
}

struct AgentRow: View {
    let agent: Agent
    var unread = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if unread {
                    Circle().fill(.tint).frame(width: 8, height: 8).transition(.scale)
                }
                Text(agent.name).font(.body.weight(unread ? .semibold : .medium)).lineLimit(1)
                Spacer()
                StatusText(status: agent.status)
            }
            Text([agent.repo, agent.target].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            if agent.total > 0 {
                ProgressView(value: Double(agent.done), total: Double(agent.total))
                    .tint(.secondary)
            }
            if agent.status != "idle", let activity = agent.activity {
                Text(activity).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

struct StatusText: View {
    let status: String

    var body: some View {
        switch status {
        case "waiting": Text("needs you").font(.caption.weight(.semibold)).foregroundStyle(.orange)
        case "working": Text("working").font(.caption).foregroundStyle(.secondary)
        default: Text("done").font(.caption).foregroundStyle(.tertiary)
        }
    }
}

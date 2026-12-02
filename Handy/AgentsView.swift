import SwiftUI

struct AgentsView: View {
    @Environment(Store.self) private var store
    @State private var showNew = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                if store.hosts.isEmpty {
                    ContentUnavailableView("No machines yet", systemImage: "desktopcomputer",
                                           description: Text("Add one in settings."))
                }
                ForEach(store.hosts) { host in
                    Section(host.name) {
                        if let error = store.errors[host.id] {
                            Label(error, systemImage: "wifi.slash").foregroundStyle(.secondary).font(.callout)
                        } else if let state = store.states[host.id] {
                            if state.sessions.isEmpty {
                                Text("Nothing running. All quiet.").foregroundStyle(.secondary)
                            }
                            ForEach(state.sessions) { agent in
                                NavigationLink(value: Route(host: host, agent: agent)) {
                                    AgentRow(agent: agent)
                                }
                                .swipeActions {
                                    Button("Jump in") { store.jump(agent, on: host) }.tint(.indigo)
                                }
                            }
                        } else {
                            ProgressView()
                        }
                    }
                }
            }
            .navigationTitle("Handy")
            .navigationDestination(for: Route.self) { ChatView(host: $0.host, agentID: $0.agent.id) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New", systemImage: "plus") { showNew = true }.disabled(store.hosts.isEmpty)
                }
            }
            .sheet(isPresented: $showNew) { NewView() }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .refreshable { await store.refresh() }
            .task(id: store.hosts) { await LiveActivity.register(store.hosts) }
            .task {
                while !Task.isCancelled {
                    await store.refresh()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }
}

struct Route: Hashable {
    let host: Host
    let agent: Agent
}

struct AgentRow: View {
    let agent: Agent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(agent.name).font(.body.weight(.medium)).lineLimit(1)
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

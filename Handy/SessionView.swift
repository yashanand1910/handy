import SwiftUI

/// A session: one Claude context holding all its work, and your threads in it. Each thread is
/// a request of yours with Claude's answers and asks to it (agentd's threads.go), so nothing
/// Claude sends you gets buried under its working notes or other threads: what waits for you
/// is on top (a question first, then answers you haven't read) until you've seen it. The
/// activity, every step and note across threads, is one tap away. A session without threads
/// (older, or run in a terminal) is its chat as before.
struct SessionView: View {
    let route: Route
    @Environment(Store.self) private var store
    @State private var showClosed = false
    /// The id the next new thread gets
    @State private var fresh = newThreadID()

    private var host: Host { store.host(named: route.host.name) ?? route.host }
    private var agent: Agent? { store.states[host.name]?.sessions.first { $0.id == route.id } }
    private var threads: [ThreadInfo]? { store.threadLists[route.id] }
    private var title: String { agent?.name ?? route.title ?? "Session" }

    var body: some View {
        Group {
            if (agent?.threads ?? 0) == 0 && threads?.isEmpty != false {
                // No threads (yet): the chat as it always was, with a way to start one
                ChatView(route: route)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { newThread } }
            } else {
                list
            }
        }
        .task(id: agent?.last ?? "") { await load() }
    }

    private var list: some View {
        let all = threads ?? []
        let open = all.filter { $0.closed != true }.sorted { (rank($0), $1.updated) < (rank($1), $0.updated) }
        let closed = all.filter { $0.closed == true }
        return List {
            if let agent, agent.busy || agent.inBackground {
                Section {
                    NavigationLink(value: route.inThread("")) {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(agent.activity.flatMap { $0.isEmpty ? nil : $0 } ?? agent.background?.last ?? "Working")
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                .contentTransition(.interpolate)
                        }
                    }
                }
            }
            Section {
                ForEach(open) { t in
                    NavigationLink(value: route.inThread(t.id)) { ThreadRow(thread: t, unread: unread(t), working: working(t)) }
                        .swipeActions { Button("Close", systemImage: "archivebox") { Task { await close(t, true) } }.tint(.gray) }
                }
            }
            if !closed.isEmpty {
                Section(isExpanded: $showClosed) {
                    ForEach(closed) { t in
                        NavigationLink(value: route.inThread(t.id)) { ThreadRow(thread: t, unread: false, working: false) }
                            .swipeActions { Button("Reopen", systemImage: "tray.and.arrow.up") { Task { await close(t, false) } }.tint(.accentColor) }
                    }
                } header: {
                    Text("Closed (\(closed.count))")
                }
            }
        }
        .listStyle(.insetGrouped)
        .animation(motion, value: open)
        .animation(motion, value: agent?.busy)
        .refreshable { await load() }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: route.inThread("")) { Image(systemName: "list.bullet.rectangle.portrait") }
                    .accessibilityLabel("Activity")
            }
            ToolbarItem(placement: .bottomBar) { newThread }
        }
        .onAppear {
            fresh = newThreadID()
            if let last = agent?.last { store.markSeen(route.id, last, on: host) } // the threads show what's new
        }
    }

    private var newThread: some View {
        NavigationLink(value: route.inThread(fresh)) {
            Label("New thread", systemImage: "square.and.pencil")
        }
    }

    /// Asked you something first, then answers you haven't read, then work on yours, then the rest.
    private func rank(_ t: ThreadInfo) -> Int {
        if t.asking { return 0 }
        if unread(t) { return 1 }
        if working(t) { return 2 }
        return 3
    }

    private func unread(_ t: ThreadInfo) -> Bool {
        t.role == "assistant" && store.threadSeen["\(route.id)#\(t.id)"] != t.last
    }

    /// Your message there is the newest, and the session is at work
    private func working(_ t: ThreadInfo) -> Bool { t.role == "user" && agent?.busy == true }

    private func load() async {
        guard Demo.screen == nil, let list = try? await API(host: host).threads(route.id) else { return }
        if store.threadLists[route.id] != list { withAnimation(motion) { store.threadLists[route.id] = list } }
    }

    private func close(_ t: ThreadInfo, _ closed: Bool) async {
        try? await API(host: host).closeThread(route.id, t.id, closed: closed)
        await load()
    }
}

/// One thread in a session's list: what you asked, and where it stands.
private struct ThreadRow: View {
    let thread: ThreadInfo
    let unread: Bool
    let working: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(thread.title).font(.body.weight(unread || thread.asking ? .semibold : .regular)).lineLimit(1)
                Text(thread.role == "user" ? "You: \(thread.text)" : thread.text)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                Text(Date(timeIntervalSince1970: TimeInterval(thread.updated)), format: .relative(presentation: .named))
                    .font(.caption2).foregroundStyle(.tertiary)
                Group {
                    if thread.asking {
                        Image(systemName: "hand.raised.fill").foregroundStyle(TaskState.attention.color)
                    } else if unread {
                        Circle().fill(.tint).frame(width: 9, height: 9)
                    } else if working {
                        ProgressView().controlSize(.mini)
                    }
                }
                .font(.caption)
                .transition(.opacity.combined(with: .scale))
            }
        }
        .animation(motion, value: unread)
        .animation(motion, value: working)
        .accessibilityElement(children: .combine)
        .accessibilityValue(thread.asking ? "Needs you" : unread ? "New answer" : working ? "Working" : "")
    }
}

/// A short id for a new thread: a few tokens in each of its messages.
func newThreadID() -> String {
    let abc = Array("abcdefghijkmnpqrstuvwxyz23456789")
    return String((0..<5).map { _ in abc.randomElement()! })
}

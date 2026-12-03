import SwiftUI
import Textual

/// A reply on its way. It shows as a bubble the moment you tap send, then follows the reply
/// until it lands in the transcript: sending, queued (Claude is mid-turn), delivered, or
/// failed with retry and delete.
struct Outgoing: Identifiable, Equatable {
    enum Phase: Equatable { case sending, queued, delivered, failed(String) }
    let id = UUID()
    let text: String
    var phase: Phase
    /// Transcript messages from you with this text when it was sent; one more means it landed.
    let before: Int
}

struct ChatView: View {
    @Environment(Store.self) private var store
    let host: Host
    let agentID: String
    @State private var draft = ""
    @State private var outbox: [Outgoing] = []
    @State private var error: String?
    /// Hidden until scrolled to where you left off, so opening never shows a scroll.
    @State private var positioned = false
    /// Where the "New" divider goes: the first message you hadn't seen when the chat opened.
    @State private var divider: String?
    @State private var atBottom = true
    @State private var olderDone = false
    @State private var loadingOlder = false
    @State private var collapsed = false
    @State private var typing = false

    private var agent: Agent? { store.states[host.name]?.sessions.first { $0.id == agentID } }
    private var messages: [Message] { store.messages[agentID] ?? [] }
    private var link: Reach { store.link(host) }
    private var canSend: Bool { link == .online }

    /// Messages after the last one you saw (tool lines don't count).
    private var unseen: [Message] {
        guard let seen = store.seen[agentID], let i = messages.lastIndex(where: { $0.id == seen }) else { return [] }
        return messages[(i + 1)...].filter { $0.role != "tool" }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !olderDone && messages.count >= 40 {
                        ProgressView().frame(maxWidth: .infinity)
                            .onAppear { Task { await loadOlder(proxy) } }
                    }
                    ForEach(rows) { row in
                        if row.id == divider { NewDivider() }
                        RowView(row: row, running: agent?.busy == true && row.id == rows.last?.id)
                            .id(row.id)
                            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 14)), removal: .opacity))
                    }
                    ForEach(outbox) { item in
                        OutgoingView(item: item, retry: { Task { await deliver(item.id) } },
                                     remove: { Task { await remove(item) } })
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    Color.clear.frame(height: 1).id("end")
                        .onAppear { atBottom = true; markSeen() }
                        .onDisappear { atBottom = false }
                }
                .padding()
                .animation(.spring(duration: 0.35), value: outbox)
                .animation(positioned ? .spring(duration: 0.4) : nil, value: messages.count)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .opacity(positioned ? 1 : 0)
            .overlay { if !positioned { ProgressView() } }
            .overlay(alignment: .bottom) {
                if positioned && !atBottom && !unseen.isEmpty {
                    Button {
                        if let id = unseen.first?.id { withAnimation(.snappy) { proxy.scrollTo(id, anchor: .top) } }
                    } label: {
                        Label("\(unseen.count) new", systemImage: "arrow.down")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.tint, in: Capsule())
                            .foregroundStyle(.white)
                            .shadow(radius: 4, y: 2)
                    }
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: atBottom)
            .animation(.snappy, value: unseen.count)
            .onAppear {
                if Demo.screen == "busy" { draft = "Can you **also** add a `test` for:\n- the drop\n- the reconnect" }
                if !messages.isEmpty { position(proxy) } else if !canSend { positioned = true } // nothing to wait for
            }
            .onChange(of: messages) { old, new in
                if !positioned { position(proxy); return }
                reconcile()
                // Follow new messages only while you're at the bottom; otherwise the pill counts them.
                if atBottom, new.last?.id != old.last?.id {
                    withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                    markSeen()
                }
            }
            .onChange(of: outbox.count) { if atBottom { withAnimation { proxy.scrollTo("end", anchor: .bottom) } } }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if let agent, agent.busy || agent.todos?.contains(where: { $0.status != "completed" }) == true {
                    ProgressCard(agent: agent)
                        .padding(.horizontal)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if collapsed { collapsedBar } else { composer }
            }
            .animation(.spring(duration: 0.35), value: agent?.busy)
        }
        .navigationTitle(agent?.name ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(agent?.name ?? "Session").font(.headline).lineLimit(1)
                    HStack(spacing: 4) {
                        Text(host.name)
                        ReachBadge(link: link)
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let agent {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Jump in", systemImage: "terminal") { store.jump(agent, on: host) }
                }
            }
        }
        .task(id: link == .online) { if link == .online { await follow() } }
        .onChange(of: agent?.queued) { reconcile() }
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 6) {
            Capsule().fill(.secondary.opacity(0.4)).frame(width: 36, height: 4)
            if !canSend {
                HStack(spacing: 4) {
                    Text(host.name)
                    ReachBadge(link: link)
                    Text("· sending is paused")
                }
                .font(.caption).foregroundStyle(.secondary)
                .transition(.opacity)
            } else if let error {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                MarkdownEditor(text: $draft, focused: $typing)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(placeholder).foregroundStyle(.tertiary)
                                .padding(.horizontal, 6).padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(.horizontal, 6)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                if agent?.busy == true {
                    Button {
                        Task { await stop() }
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.title2)
                    }
                    .tint(.secondary)
                    .disabled(!canSend)
                    .accessibilityLabel("Stop")
                    .transition(.scale.combined(with: .opacity))
                }
                Button {
                    send()
                } label: {
                    Image(systemName: canSend ? (agent?.busy == true ? "text.append" : "arrow.up.circle.fill") : "lock.circle.fill")
                        .font(.title2)
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel(agent?.busy == true ? "Queue" : "Send")
                .disabled(!canSend || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .animation(.snappy, value: agent?.busy)
        .animation(.easeInOut, value: canSend)
        .padding(.horizontal)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(.bar)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 12).onEnded { g in
            if g.translation.height > 30 {
                typing = false
                withAnimation(.snappy) { collapsed = true }
            }
        })
    }

    /// The input box swiped away: a slim bar, so the chat gets the whole screen.
    private var collapsedBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.up")
            Text(draft.isEmpty ? placeholder : draft).lineLimit(1)
                .foregroundStyle(draft.isEmpty ? .secondary : .primary)
            Spacer()
            if !canSend { ReachBadge(link: link) }
        }
        .font(.subheadline)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar, in: Capsule())
        .padding(.horizontal).padding(.bottom, 4)
        .contentShape(Capsule())
        .onTapGesture { expand() }
        .gesture(DragGesture(minimumDistance: 12).onEnded { g in if g.translation.height < -20 { expand() } })
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var placeholder: String {
        if !canSend { return "\(host.name) is \(link.label)" }
        return agent?.busy == true ? "Queue a reply" : "Reply"
    }

    private func expand() {
        withAnimation(.snappy) { collapsed = false }
        typing = true
    }

    // MARK: Loading

    /// Opens at the first message you hadn't seen, or at the bottom.
    private func position(_ proxy: ScrollViewProxy) {
        divider = unseen.first?.id
        if let divider {
            proxy.scrollTo(divider, anchor: .top)
        } else {
            proxy.scrollTo("end", anchor: .bottom)
        }
        // Reveal after this layout pass, so the jump itself is never visible.
        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.2)) { positioned = true } }
    }

    /// Streams new messages, starting after the newest one we already have.
    private func follow() async {
        var backoff: Double = 0.5
        while !Task.isCancelled {
            do {
                for try await event in API(host: host).events(session: agentID, after: messages.last?.id) where event.name == "messages" {
                    backoff = 0.5
                    guard let e = try? JSONDecoder().decode(MessagesEvent.self, from: event.data) else { continue }
                    if e.reset {
                        if e.messages != messages { store.messages[agentID] = e.messages }
                        olderDone = false
                    } else if !e.messages.isEmpty {
                        store.messages[agentID] = messages + e.messages
                    }
                    if !positioned && messages.isEmpty { positioned = true } // an empty chat
                }
            } catch {}
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 8)
        }
    }

    /// Scrolled to the top: prepend the page before, keeping your place.
    private func loadOlder(_ proxy: ScrollViewProxy) async {
        guard positioned, !loadingOlder, let first = messages.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        guard let older = try? await API(host: host).messages(agentID, before: first) else { return }
        if older.isEmpty { olderDone = true; return }
        store.messages[agentID] = older + messages
        proxy.scrollTo(first, anchor: .top)
    }

    private func markSeen() {
        if positioned, let last = messages.last(where: { $0.role != "tool" }) { store.markSeen(agentID, last.id) }
    }

    // MARK: Sending

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }
        draft = ""
        let item = Outgoing(text: text, phase: .sending, before: count(text))
        outbox.append(item)
        Task { await deliver(item.id) }
    }

    private func deliver(_ id: UUID) async {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[i].phase = .sending
        let text = outbox[i].text
        do {
            let queued = try await API(host: host).send(agentID, text)
            set(id, queued ? .queued : .delivered)
            error = nil
        } catch {
            set(id, .failed(error.localizedDescription))
        }
    }

    private func remove(_ item: Outgoing) async {
        if item.phase == .queued {
            do { try await API(host: host).unqueue(agentID, item.text) } catch {
                self.error = "Already sent"
                return
            }
        }
        outbox.removeAll { $0.id == item.id }
    }

    private func stop() async {
        do { try await API(host: host).stop(agentID) } catch { self.error = error.localizedDescription }
    }

    /// Drops replies that reached the transcript, and marks queued ones agentd has sent.
    private func reconcile() {
        let queued = agent?.queued ?? []
        outbox.removeAll { count($0.text) > $0.before }
        for i in outbox.indices where outbox[i].phase == .queued && !queued.contains(outbox[i].text) {
            outbox[i].phase = .delivered
        }
    }

    private func set(_ id: UUID, _ phase: Outgoing.Phase) {
        if let i = outbox.firstIndex(where: { $0.id == id }) { outbox[i].phase = phase }
        reconcile()
    }

    private func count(_ text: String) -> Int {
        messages.filter { $0.role == "user" && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == text }.count
    }
}

/// Marks where unread messages start.
struct NewDivider: View {
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(.tint).frame(height: 1)
            Text("New").font(.caption.weight(.semibold)).foregroundStyle(.tint)
            Rectangle().fill(.tint).frame(height: 1)
        }
        .padding(.vertical, 4)
    }
}

struct OutgoingView: View {
    let item: Outgoing
    let retry: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 40)
                UserBubble(text: item.text, tint: tint)
                    .opacity(item.phase == .sending ? 0.6 : 1)
            }
            HStack(spacing: 8) {
                switch item.phase {
                case .sending:
                    ProgressView().controlSize(.mini)
                    Text("Sending")
                case .queued:
                    Image(systemName: "clock")
                    Text("Queued, goes in when Claude finishes")
                    Button("Cancel", action: remove)
                case .delivered:
                    Image(systemName: "checkmark")
                    Text("Delivered")
                case .failed(let why):
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                    Text("Not sent").help(why)
                    Button("Retry", action: retry)
                    Button("Delete", role: .destructive, action: remove)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .buttonStyle(.borderless)
        }
        .contextMenu {
            if case .failed(let why) = item.phase { Text(why) }
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
        }
    }

    private var tint: Color {
        if case .failed = item.phase { return .red }
        return .accentColor
    }
}

/// The chat as rows: a message, or a run of tool calls folded into one line.
struct Row: Identifiable, Equatable {
    let id: String
    let role: String // user | assistant | tools
    let messages: [Message]
}

extension ChatView {
    var rows: [Row] {
        var out: [Row] = []
        for m in messages {
            if m.role == "tool", let last = out.last, last.role == "tools" {
                out[out.count - 1] = Row(id: last.id, role: "tools", messages: last.messages + [m])
            } else {
                out.append(Row(id: m.id, role: m.role == "tool" ? "tools" : m.role, messages: [m]))
            }
        }
        return out
    }
}

struct RowView: View {
    let row: Row
    let running: Bool

    var body: some View {
        switch row.role {
        case "user":
            HStack {
                Spacer(minLength: 48)
                UserBubble(text: row.messages[0].text, tint: .accentColor)
            }
        case "tools":
            ToolsView(tools: row.messages, running: running)
        default:
            RichText(text: row.messages[0].text)
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.messages[0].text }
                }
        }
    }
}

struct UserBubble: View {
    let text: String
    let tint: Color

    var body: some View {
        InlineText(markdown: text)
            .textual.textSelection(.enabled)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// Tool calls ("Bash: Run tests") folded into "N steps", expandable, each with an icon.
struct ToolsView: View {
    let tools: [Message]
    let running: Bool
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: running ? "gearshape.2" : "checkmark.circle")
                        .symbolEffect(.rotate, isActive: running)
                    Text(tools.count == 1 ? tools[0].text : "\(tools.count) steps · \(tools.last?.text ?? "")")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if tools.count > 1 {
                        Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(tools.count == 1)
            if open {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(tools) { t in
                        Label(t.text, systemImage: Self.icon(t.text))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .padding(.leading, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    static func icon(_ summary: String) -> String {
        let tool = summary.prefix { $0 != ":" }
        switch tool {
        case "Bash": return "terminal"
        case "Read": return "doc.text"
        case "Edit", "Write", "MultiEdit", "NotebookEdit": return "pencil"
        case "Grep", "Glob": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Agent", "Task": return "person.2"
        case "TodoWrite", "TaskCreate", "TaskUpdate": return "checklist"
        default: return "wrench.and.screwdriver"
        }
    }
}

/// The current turn, pinned above the reply box: what Claude is doing and its todo list.
struct ProgressCard: View {
    let agent: Agent
    @State private var open = false

    private var todos: [Todo] { agent.todos ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                HStack(spacing: 8) {
                    if agent.status == "waiting" {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                            .symbolEffect(.wiggle, options: .repeat(.periodic(delay: 2)))
                    } else if agent.busy {
                        Image(systemName: "sparkle").foregroundStyle(.tint)
                            .symbolEffect(.breathe)
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(agent.status == "waiting" ? "Needs you" : agent.busy ? "Working" : "Paused")
                            .font(.subheadline.weight(.semibold))
                        if let a = agent.activity, !a.isEmpty {
                            Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                .contentTransition(.opacity)
                        }
                    }
                    Spacer(minLength: 0)
                    if agent.total > 0 {
                        Gauge(value: Double(agent.done), in: 0...Double(agent.total)) {
                            Text("\(agent.done)/\(agent.total)").font(.caption2.monospacedDigit())
                        }
                        .gaugeStyle(.accessoryCircularCapacity)
                        .scaleEffect(0.6)
                        .frame(width: 34, height: 34)
                        .tint(.accentColor)
                    }
                    if !todos.isEmpty {
                        Image(systemName: "chevron.up").font(.caption).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(todos.isEmpty)
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: t.status == "completed" ? "checkmark.circle.fill" : t.status == "in_progress" ? "circle.dotted.circle" : "circle")
                                .foregroundStyle(t.status == "completed" ? Color.green : t.status == "in_progress" ? Color.accentColor : Color.secondary)
                            Text(t.text)
                                .strikethrough(t.status == "completed")
                                .foregroundStyle(t.status == "completed" ? .secondary : .primary)
                        }
                        .font(.caption)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(agent.status == "waiting" ? Color.orange.opacity(0.6) : Color(.separator).opacity(0.4)))
        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
        .animation(.snappy, value: agent.activity)
        .animation(.snappy, value: agent.done)
    }
}

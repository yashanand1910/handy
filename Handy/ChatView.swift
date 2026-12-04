import SwiftUI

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
struct ScrollEdges: Equatable {
    let top: Bool
    let bottom: Bool
    let belowView: CGFloat // content hidden under the bottom edge, rounded to 10pt
    let insets: CGFloat    // top + bottom insets (navigation bar, input)
    let container: CGFloat // visible height: shrinks when the input or keyboard grows
}

struct ChatView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let route: Route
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
    @State private var stripOpen = false
    @State private var keyboard = KeyboardFrame()
    /// The one source of scrolling. It follows the message you scrolled to, so messages
    /// added above (older pages) or below (new ones) don't move what you're reading.
    @State private var scroll = ScrollPosition(edge: .bottom)
    /// A row to flash, after tapping the activity strip scrolls to it.
    @State private var flash: String?
    @State private var belowView: CGFloat = 0
    /// Stuck to the bottom: layout changes keep you there. Only your own drag unsticks it.
    @State private var stick = true
    @State private var dragging = false

    private var host: Host { store.host(named: route.host.name) ?? route.host }
    private var agentID: String { route.id }
    private var agent: Agent? { store.states[host.name]?.sessions.first { $0.id == agentID } }
    private var messages: [Message] { store.messages[agentID] ?? [] }
    private var link: Reach { store.link(host) }
    private var canSend: Bool { link == .online }
    private var title: String { agent?.name ?? route.title ?? "Session" }
    private var draft: Binding<String> {
        Binding(get: { store.drafts[agentID] ?? "" },
                set: { store.drafts[agentID] = $0.isEmpty ? nil : $0 })
    }

    /// Messages after the last one you saw (tool lines don't count).
    private var unseen: [Message] {
        guard let seen = store.seen[agentID], let i = messages.lastIndex(where: { $0.id == seen }) else { return [] }
        return messages[(i + 1)...].filter { $0.role != "tool" }
    }

    var body: some View {
        Group {
            ScrollView {
                // Not lazy: rows keep their measured heights, so scrolling up never re-lays out
                // what's above you.
                VStack(alignment: .leading, spacing: 14) {
                    if loadingOlder {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    ForEach(rows) { row in
                        if row.id == divider { NewDivider() }
                        RowView(row: row, running: agent?.busy == true && row.id == rows.last?.id, flash: flash == row.id)
                            .id(row.id)
                            .transition(.opacity.combined(with: .offset(y: 14)))
                    }
                    ForEach(outbox) { item in
                        OutgoingView(item: item, retry: { Task { await deliver(item.id) } },
                                     remove: { Task { await remove(item) } })
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    // What agentd still holds, even if this chat was closed when you sent it.
                    ForEach(held, id: \.text) { h in
                        OutgoingView(item: h.item, retry: { Task { await retryHeld(h.text) } },
                                     remove: { Task { try? await API(host: host).unqueue(agentID, h.text) } })
                            .transition(.opacity)
                    }
                    Color.clear.frame(height: 12).id("end")
                }
                .scrollTargetLayout()
                .padding(.horizontal)
                .padding(.top, 8)
            }
            .scrollPosition($scroll)
            // Where you are: at the bottom (follow new messages, mark read), or near the top
            // (fetch the page before).
            .onScrollGeometryChange(for: ScrollEdges.self) { g in
                let visibleBottom = g.contentOffset.y + g.containerSize.height - g.contentInsets.bottom
                return ScrollEdges(top: g.contentOffset.y + g.contentInsets.top < 400,
                                   bottom: visibleBottom >= g.contentSize.height - 60,
                                   belowView: max(0, (g.contentSize.height - visibleBottom) / 10).rounded() * 10,
                                   insets: g.contentInsets.top + g.contentInsets.bottom,
                                   container: g.containerSize.height)
            } action: { _, edges in
                if edges.bottom {
                    stick = true
                } else if dragging {
                    stick = false
                } else if stick {
                    scroll.scrollTo(edge: .bottom) // a layout change, not you: stay at the bottom
                    return
                }
                layoutLog.notice("scroll edges top \(edges.top) bottom \(edges.bottom) below \(edges.belowView) at \(Date().timeIntervalSince1970)")
                belowView = edges.belowView
                if atBottom != edges.bottom { atBottom = edges.bottom }
                if edges.bottom { markSeen() }
                if edges.top && positioned && !olderDone && messages.count >= 40 { Task { await loadOlder() } }
            }
            // iOS already ends the chat at the input's top edge (it's the keyboard's
            // accessory); not clipping there lets messages scroll on under the glass.
            .scrollClipDisabled()
            .onScrollPhaseChange { _, phase in dragging = phase == .interacting || phase == .decelerating }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // At the bottom, anything that changes size (a message, the input, a late layout)
            // keeps you at the bottom. Scrolled up, nothing moves what you're reading.
            .defaultScrollAnchor(atBottom ? .bottom : .top, for: .sizeChanges)
            .scrollDismissesKeyboard(.interactively)
            .opacity(positioned ? 1 : 0)
            .overlay { if !positioned { ProgressView() } }
            .overlay(alignment: .bottom) {
                if positioned && !atBottom && !unseen.isEmpty {
                    Button {
                        if let id = unseen.first?.id { stick = false; withAnimation(.snappy) { scroll.scrollTo(id: id, anchor: .top) } }
                    } label: {
                        Label("\(unseen.count) new", systemImage: "arrow.down")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.glassProminent)
                    .padding(.bottom, keyboard.overlap + 10)
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: atBottom)
            .animation(.snappy, value: unseen.count)
            .onAppear {
                if !messages.isEmpty { position() } else if !canSend { positioned = true } // nothing to wait for
            }
            .onChange(of: messages) { old, new in
                if !positioned { position(); return }
                reconcile()
                // Follow new messages only while you're at the bottom; otherwise the pill counts them.
                if atBottom, new.last?.id != old.last?.id {
                    withAnimation(.spring(duration: 0.35)) { scroll.scrollTo(edge: .bottom) }
                    markSeen()
                }
            }
            .onChange(of: outbox.count) { old, new in
                if new > old { withAnimation(.spring(duration: 0.35)) { scroll.scrollTo(edge: .bottom) } }
            }
            .onChange(of: flash) {
                if let id = flash { stick = false; withAnimation(.snappy) { scroll.scrollTo(id: id, anchor: .center) } }
            }
            // The input (or keyboard) grew: if that's all that pushed the end out of view, you
            // were at the bottom, so stay there.
            .onChange(of: keyboard.overlap) { old, new in
                layoutLog.notice("overlap \(old) -> \(new), atBottom \(atBottom), below \(belowView)")
                if atBottom || belowView <= max(0, new - old) + 60 {
                    withAnimation { scroll.scrollTo(edge: .bottom) }
                }
            }
        }
        .background(KeyboardAccessory(frame: keyboard, content: inputBar.environment(store)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(title).font(.headline).lineLimit(1)
                    HStack(spacing: 4) {
                        Text(host.name)
                        ReachBadge(link: link)
                        if agent == nil && positioned { Text("· closed") }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let agent, agent.attach != nil {
                        Button("Jump in", systemImage: "terminal") { store.jump(agent, on: host) }
                    }
                    if agent != nil {
                        Button("Close session", systemImage: "xmark.circle", role: .destructive) {
                            Task {
                                try? await API(host: host).close(agentID)
                                dismiss()
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
        }
        .task(id: link == .online) { if link == .online { await follow() } }
        .onChange(of: agent?.queued) { reconcile() }
        .onAppear {
            store.visible = agentID
            if Demo.screen == "busy" { draft.wrappedValue = "Can you **also** add a `test` for:\n- the drop\n- the reconnect" }
        }
        .onDisappear {
            if atBottom { markSeen() }
            store.visible = nil
        }
    }

    // MARK: Input

    /// The floating input: the current turn latched on top, then the reply box. Both are
    /// glass in one container, so they read as one piece and morph as the strip comes and goes.
    private var inputBar: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 8) {
                if let agent, agent.busy || agent.todos?.contains(where: { $0.status != "completed" }) == true {
                    ActivityStrip(agent: agent, open: $stripOpen, canStop: canSend, stop: { Task { await stop() } },
                                  show: { showRunning() })
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !canSend {
                    HStack(spacing: 4) {
                        Text(host.name)
                        ReachBadge(link: link)
                        Text("· sending is paused")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } else if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if collapsed { collapsedPill } else { replyRow }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .animation(.spring(duration: 0.35), value: agent?.busy)
        .animation(.spring(duration: 0.35), value: collapsed)
        .animation(.easeInOut, value: canSend)
    }

    private var replyRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            MarkdownEditor(text: draft, focused: $typing)
                .overlay(alignment: .topLeading) {
                    if draft.wrappedValue.isEmpty {
                        Text(placeholder).foregroundStyle(.tertiary)
                            .padding(.horizontal, 6).padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 2)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            Button(action: send) {
                Image(systemName: canSend ? (agent?.busy == true ? "text.append" : "arrow.up") : "lock.fill")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .accessibilityLabel(agent?.busy == true ? "Queue" : "Send")
            .disabled(!canSend || draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { g in
            if g.translation.height > 40 && abs(g.translation.width) < 40 {
                typing = false
                collapsed = true
            }
        })
    }

    /// The reply box swiped away: a slim pill, so the chat gets the whole screen.
    private var collapsedPill: some View {
        Button {
            collapsed = false
            typing = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.up")
                Text(draft.wrappedValue.isEmpty ? placeholder : draft.wrappedValue).lineLimit(1)
                    .foregroundStyle(draft.wrappedValue.isEmpty ? .secondary : .primary)
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { g in
            if g.translation.height < -20 { collapsed = false; typing = true }
        })
    }

    private var placeholder: String {
        if !canSend { return "\(host.name) is \(link.label)" }
        if agent == nil { return "Reply to resume" }
        return agent?.busy == true ? "Queue a reply" : "Reply"
    }

    /// Tapping what Claude is doing scrolls to it in the chat and flashes it.
    private func showRunning() {
        guard let row = rows.last(where: { $0.role == "tools" }) ?? rows.last else { return }
        flash = nil
        DispatchQueue.main.async { flash = row.id }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if flash == row.id { flash = nil }
        }
    }

    // MARK: Loading

    /// Opens at the first message you hadn't seen, or at the bottom.
    private func position() {
        divider = unseen.first?.id
        if let divider {
            stick = false
            scroll.scrollTo(id: divider, anchor: .top)
        } else {
            scroll.scrollTo(edge: .bottom)
        }
        // Reveal after this layout pass, so the jump itself is never visible. Opening at the
        // bottom means everything is read (the bottom edge already "appeared" while hidden).
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.2)) { positioned = true }
            if divider == nil { markSeen() }
        }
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

    /// Near the top: prepend the page before. The scroll position stays on the message you
    /// were reading.
    private func loadOlder() async {
        guard !loadingOlder, let first = messages.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        guard let older = try? await API(host: host).messages(agentID, before: first) else { return }
        if older.isEmpty { olderDone = true; return }
        store.messages[agentID] = older + messages
    }

    private func markSeen() {
        if positioned, let last = messages.last(where: { $0.role != "tool" }) { store.markSeen(agentID, last.id) }
    }

    // MARK: Sending

    /// Queued and failed replies agentd holds that this chat isn't already showing.
    private var held: [(text: String, item: Outgoing)] {
        let shown = Set(outbox.map(\.text))
        let queued = (agent?.queued ?? []).filter { !shown.contains($0) }.map { ($0, Outgoing(text: $0, phase: .queued, before: 0)) }
        let failed = (agent?.failed ?? []).filter { !shown.contains($0) }
            .map { ($0, Outgoing(text: $0, phase: .failed("It didn't reach Claude after 3 tries"), before: 0)) }
        return failed + queued
    }

    private func retryHeld(_ text: String) async {
        do { try await API(host: host).retry(agentID, text) } catch { self.error = error.localizedDescription }
    }

    private func send() {
        let text = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }
        draft.wrappedValue = ""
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

/// The current turn, latched onto the input: what Claude is doing, progress, and Stop. Tap
/// it for the todo list.
struct ActivityStrip: View {
    let agent: Agent
    @Binding var open: Bool
    let canStop: Bool
    let stop: () -> Void
    /// Scroll the chat to what's running.
    let show: () -> Void

    private var todos: [Todo] { agent.todos ?? [] }
    private var waiting: Bool { agent.status == "waiting" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button(action: show) {
                    HStack(spacing: 10) {
                        Group {
                            if waiting {
                                Image(systemName: "hand.raised.fill")
                                    .symbolEffect(.wiggle, options: .repeat(.periodic(delay: 2)))
                            } else if agent.busy {
                                Image(systemName: "sparkle").symbolEffect(.breathe)
                            } else {
                                Image(systemName: "checklist")
                            }
                        }
                        .foregroundStyle(waiting ? TaskState.attention.color : agent.busy ? TaskState.active.color : TaskState.done.color)
                        .font(.body.weight(.semibold))
                        .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(waiting ? "Needs you" : agent.busy ? "Working" : "Todo")
                                .font(.subheadline.weight(.semibold))
                            if let a = agent.activity, !a.isEmpty {
                                Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    .contentTransition(.interpolate)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows it in the chat")
                if agent.total > 0 {
                    Button {
                        withAnimation(.snappy) { open.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text("\(agent.done)/\(agent.total)").font(.caption.monospacedDigit().weight(.semibold))
                            Image(systemName: "chevron.up").font(.caption2.weight(.bold))
                                .rotationEffect(.degrees(open ? 180 : 0))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("Todo list")
                }
                if agent.busy {
                    Button(action: stop) {
                        Image(systemName: "stop.fill").font(.caption).frame(width: 28, height: 28)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .disabled(!canStop)
                    .accessibilityLabel("Stop")
                }
            }
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                        let state = TaskState(t.status)
                        Label {
                            Text(t.text)
                        } icon: {
                            Image(systemName: state.symbol)
                        }
                        .font(.caption)
                        .foregroundStyle(state.color)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(waiting ? .regular.tint(.orange.opacity(0.25)).interactive() : .regular.interactive(),
                     in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(.snappy, value: agent.activity)
        .animation(.snappy, value: agent.done)
        .sensoryFeedback(.warning, trigger: waiting) { _, new in new }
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
    var flash = false

    var body: some View {
        Group {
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
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.accentColor.opacity(flash ? 0.18 : 0))
                .padding(-6)
                .animation(.easeInOut(duration: 0.4), value: flash)
        }
    }
}

struct UserBubble: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(inlineMarkdown(text))
            .textSelection(.enabled)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// Tool calls ("Bash: Run tests") folded into "N steps", expandable, each with an icon.
/// Tool calls ("Bash: Run tests") folded into "N steps", expandable. Colours follow
/// TaskState everywhere: the running step is active, finished ones are done (grey).
struct ToolsView: View {
    let tools: [Message]
    let running: Bool
    @State private var open = false

    private var state: TaskState { running ? .active : .done }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: running ? "gearshape.2" : TaskState.done.symbol)
                        .symbolEffect(.rotate, isActive: running)
                    Text(tools.count == 1 ? tools[0].text : "\(tools.count) steps · \(tools.last?.text ?? "")")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if tools.count > 1 {
                        Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .font(.caption)
                .foregroundStyle(state.color)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(tools.count == 1)
            .phaseAnimator(running ? [0.55, 1.0] : [1.0]) { v, phase in v.opacity(phase) } animation: { _ in .easeInOut(duration: 0.9) }
            if open {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(tools.enumerated()), id: \.element.id) { i, t in
                        let step: TaskState = running && i == tools.count - 1 ? .active : .done
                        Label {
                            Text(t.text)
                        } icon: {
                            Image(systemName: Self.icon(t.text))
                        }
                        .font(.caption)
                        .foregroundStyle(step.color)
                        .lineLimit(2)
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


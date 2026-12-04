import OSLog
import SwiftUI

/// Layout numbers for CI (demo mode): `log show --predicate 'subsystem == "dev.yashanand.handy"'`.
let layoutLog = Logger(subsystem: "dev.yashanand.handy", category: "layout")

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
    /// Sent while Claude was mid-turn: it waits in the queue bubble, not the chat, until
    /// agentd hands it over.
    var queuing = false
    /// agentd has listed it as queued; only then does dropping off that list mean sent.
    var listed = false

    var waiting: Bool { phase == .queued || (queuing && phase == .sending) }
}

/// A reply waiting for Claude's turn to end, as the queue bubble shows it.
struct Queued: Identifiable, Equatable {
    let text: String
    let sending: Bool // not yet confirmed by agentd
    var id: String { text }
}
struct ScrollEdges: Equatable {
    let top: Bool
    let bottom: Bool // near enough that you're "at the bottom"
    let flush: Bool  // the very end is in view, clear of the input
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
    /// You're following the end. Only your own scrolling changes it; anything else that
    /// pushes the end out of view (a message, the input, the task strip) is undone.
    @State private var atBottom = true
    /// The very end is in view right now (not merely near it).
    @State private var flush = true
    /// The end of the chat is on screen right now, measured (atBottom is what you intend:
    /// following; this is what's true). The bubble shows whenever it isn't.
    @State private var nearBottom = true
    /// The chat is scrolling you somewhere itself (to the first new reply): following the
    /// end waits until it lands, or it would pull you straight back down.
    @State private var jumping = false
    /// The whole chat fits on screen, so nothing in it is out of view.
    @State private var fits = false
    @State private var userScrolling = false
    /// Your finger is on the chat (not momentum), for "drag down puts the input away".
    @State private var dragging = false
    /// The queue's bubbles are open over a blurred chat.
    @State private var queueOpen = false
    /// Tap-to-answer choices for Claude's last message, when it asks something.
    @State private var asks: Asks?
    /// The status bar plus the title bar, measured from the chat (for the open queue's room).
    @State private var headerHeight: CGFloat = 0
    /// The chat's visible height, between the header and the input (less with the keyboard up).
    @State private var room: CGFloat = 400
    /// Scrolls on command. ScrollPosition can't: setting it to the edge it already holds is
    /// no change, so "back to the bottom" silently did nothing after the first time.
    @State private var proxy: ScrollViewProxy?
    @State private var olderDone = false
    @State private var loadingOlder = false
    @State private var collapsed = false
    @State private var typing = false
    @State private var stripOpen = false
    /// How many of the newest rows are on screen; scrolling to the top shows more.
    @State private var window = 50
    /// The one source of scrolling. It follows the message you scrolled to, so rows added
    /// above (older pages) don't move what you're reading.
    @State private var scroll = ScrollPosition(edge: .bottom)

    private var host: Host { store.host(named: route.host.name) ?? route.host }
    private var agentID: String { route.id }
    private var agent: Agent? { store.states[host.name]?.sessions.first { $0.id == agentID } }
    private var messages: [Message] { store.messages[agentID] ?? [] }
    private var link: Reach { store.link(host) }
    private var canSend: Bool { link == .online }
    private var title: String { agent?.name ?? route.title ?? "Session" }
    /// Claude's replies you haven't seen, for the pill.
    private var unseenReplies: [Message] { unseen.filter { $0.role == "assistant" } }

    /// Messages after the last one you saw (tool lines don't count).
    private var unseen: [Message] {
        guard let seen = store.seen[agentID], let i = messages.lastIndex(where: { $0.id == seen }) else { return [] }
        return messages[(i + 1)...].filter { $0.role != "tool" }
    }

    /// The steps Claude is running right now. They live in the strip above the input, and
    /// join the chat once the turn moves on.
    private func running(_ rows: [Row]) -> Row? {
        agent?.busy == true && rows.last?.role == "tools" ? rows.last : nil
    }

    var body: some View {
        let rows = self.rows
        let current = running(rows)
        let settled = current == nil ? rows : Array(rows.dropLast())
        let shown = Array(settled.suffix(window))
        // Scrolled up: a way back down, which also counts Claude's replies you haven't seen
        let pill = positioned && !nearBottom
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: rows keep their measured heights, so scrolling up never re-lays out
                // what's above you. Only the newest rows are built (see window).
                VStack(alignment: .leading, spacing: 14) {
                    if loadingOlder {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    ForEach(shown) { row in
                        if row.id == divider { NewDivider() }
                        RowView(row: row)
                            .id(row.id)
                            // Your own message takes the place of its sent bubble: no second entrance
                            .transition(row.role == "user" ? AnyTransition.identity : AnyTransition.opacity)
                    }
                    ForEach(outbox.filter { !$0.waiting }) { item in
                        OutgoingView(item: item, retry: { Task { await deliver(item.id) } },
                                     remove: { Task { await remove(item) } })
                            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 12)), removal: .identity))
                    }
                    // Replies agentd gave up on, even if this chat was closed when you sent them.
                    ForEach(failed, id: \.text) { h in
                        OutgoingView(item: h.item, retry: { Task { await retryHeld(h.text) } },
                                     remove: { Task { try? await API(host: host).unqueue(agentID, h.text) } })
                            .transition(.opacity)
                    }
                    Color.clear.frame(height: 12).id("end")
                }
                .scrollTargetLayout()
                .padding(.horizontal)
                .padding(.top, 8)
                // The finished steps join the chat in step with the strip leaving
                .animation(motion, value: agent?.busy)
                // Hidden (not the scroll view, so the bars' blur still finds it) until positioned
                .opacity(positioned ? 1 : 0)
            }
            .scrollPosition($scroll)
            // Where you are: at the bottom (follow new messages, mark read), or near the top
            // (show older rows, then fetch the page before).
            .onScrollGeometryChange(for: ScrollEdges.self) { g in
                // The visible rect spans the whole screen, bars included; the chat's own end is
                // where the input starts. (containerSize already leaves out the header and input:
                // subtracting the input again judged the end 200pt early.)
                let visibleBottom = g.visibleRect.maxY - g.contentInsets.bottom
                return ScrollEdges(top: g.contentOffset.y + g.contentInsets.top < 400,
                                   bottom: visibleBottom >= g.contentSize.height - 60,
                                   flush: visibleBottom >= g.contentSize.height - 2)
            } action: { old, edges in
                if Demo.screen != nil { layoutLog.notice("scroll edges top \(edges.top) bottom \(edges.bottom) flush \(edges.flush) following \(atBottom)") }
                if flush != edges.flush { flush = edges.flush }
                if nearBottom != edges.bottom { nearBottom = edges.bottom }
                if jumping { return }
                if edges.bottom {
                    if !atBottom { atBottom = true }
                    markSeen()
                } else if userScrolling {
                    atBottom = false
                }
                // Following, and something other than you moved the end out of view: go back, in
                // the same motion as whatever moved it (the input, the strip, a message)
                // (only from the very end: near it, the input opens over the chat instead)
                if atBottom && !userScrolling && old.flush && !edges.flush { toBottom(animated: positioned) }
                if edges.top && positioned { showOlder(settled.count) }
            }
            .onScrollPhaseChange { _, phase in
                userScrolling = phase == .interacting || phase == .decelerating
                dragging = phase == .interacting
            }
            // Dragging the chat down (back through it) puts the input away
            // (in 8pt steps: this runs while you scroll, and needn't on every frame)
            .onScrollGeometryChange(for: Int.self) { Int($0.contentOffset.y / 8) } action: { old, new in
                if dragging && new < old { putInputAway() }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.top } action: { _, top in headerHeight = top }

            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentSize.height <= g.containerSize.height // the height between the header and the input
            } action: { _, f in fits = f }
            // So does tapping the chat (its buttons and links still win)
            .onTapGesture { putInputAway() }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // At the bottom, anything that changes size (a message, the input, the keyboard, the
            // current task coming and going) keeps you at the bottom. Scrolled up, nothing moves.
            .defaultScrollAnchor(atBottom ? .bottom : .top, for: .sizeChanges)
            .scrollDismissesKeyboard(.interactively)
            // Like Messages: the chat itself blurs away under the bar, progressively, with no
            // background of its own (the system's soft scroll edge effect)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .onAppear { self.proxy = proxy }
        }
        .overlay { if !positioned { ProgressView() } }
        // The open queue blurs the chat behind it; tap the chat to close it
        .overlay {
            if queueOpen {
                Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                    .onTapGesture { withAnimation(.snappy(duration: 0.22)) { queueOpen = false } }
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            ZStack(alignment: .bottomLeading) {
                if pill {
                    // One bubble: an arrow in a circle, stretching to "↓ 3 new" when replies
                    // arrive. Left, just above the task strip or the input.
                    Button {
                        if let id = unseenReplies.first?.id {
                            // Taking you to them is reading them
                            jump(to: id)
                            markSeen()
                        } else {
                            atBottom = true
                            toBottom(animated: true)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down")
                            if !unseenReplies.isEmpty {
                                Text("\(unseenReplies.count) new")
                                    .contentTransition(.numericText())
                                    .transition(.opacity.combined(with: .scale(0.6, anchor: .leading)))
                            }
                        }
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(unseenReplies.isEmpty ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
                        .padding(.horizontal, unseenReplies.isEmpty ? 0 : 14)
                        .frame(minWidth: MarkdownEditor.lineHeight, minHeight: MarkdownEditor.lineHeight)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(unseenReplies.isEmpty ? Glass.regular.interactive() : Glass.regular.tint(.accentColor).interactive(), in: Capsule())
                    .accessibilityLabel(unseenReplies.isEmpty ? "Scroll to the bottom" : "\(unseenReplies.count) new replies")
                    .transition(.scale(0.6, anchor: .bottomLeading).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 12)
            .padding(.bottom, gutter)
            .animation(motion, value: unseenReplies.count)
            .animation(motion, value: pill)
        }
        // The input floats over the chat's end: the chat scrolls on under its glass, and its
        // height (task strip, more lines, the keyboard) is the chat's bottom inset.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatInput(agentID: agentID, agent: agent, steps: current?.messages ?? [], queue: queue, asks: asks, room: room, host: host, link: link,
                      error: error, collapsed: $collapsed, typing: $typing, stripOpen: $stripOpen, queueOpen: $queueOpen,
                      send: send, stop: { Task { await stop() } }, cancel: { q in Task { await cancel(q) } },
                      permit: { c in Task { await permit(c) } })
                // Whatever changes the input's height (the strip opening, a new line, the queue)
                // moves the chat up with it only when the very end is in view. Even slightly
                // above it, the input opens over the chat and nothing scrolls.
                // Room for the open queue: from under the header down to the input's top, measured
                // on screen (the scroll insets counted the keyboard twice, leaving no room)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { _, top in
                    room = max(120, top - headerHeight)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                    if flush && positioned && abs(new - old) > 0.5 { toBottom(animated: true) }
                }
        }
        .onAppear {
            if !messages.isEmpty { position() } else if !canSend { positioned = true } // nothing to wait for
        }
        .onChange(of: messages) { old, new in
            if !positioned { position(); return }
            reconcile()
            // Follow new messages only while you're at the bottom; otherwise the pill counts them.
            if atBottom, new.last?.id != old.last?.id {
                toBottom(animated: true)
                markSeen()
            }
        }
        .onChange(of: queue.isEmpty) { if queue.isEmpty { withAnimation(.snappy(duration: 0.22)) { queueOpen = false } } }
        .onChange(of: outbox.count) { old, new in
            // Your own reply always takes you to the end
            if new > old { atBottom = true; toBottom(animated: true) }
        }
        // Native title and floating glass buttons; the chat blurs away under them
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The one place a chat shows status: the machine, its dot and what it's doing
            // (online, connecting, offline…), and whether the session is closed. A custom
            // view, since the native subtitle drops the dot and its colour.
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(title).font(.headline).lineLimit(1)
                    HStack(spacing: 4) {
                        Text(host.name)
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(link.color)
                            .symbolEffect(.pulse, isActive: link == .connecting)
                        Text(link.label).foregroundStyle(link == .online ? AnyShapeStyle(.secondary) : AnyShapeStyle(link.color))
                            .contentTransition(.interpolate)
                        if let model = agent?.model, !model.isEmpty { Text("· \(model)") }
                        if agent == nil && positioned { Text("· closed") }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .animation(motion, value: link)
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
        .task(id: link == .online) { if link == .online && Demo.screen == nil { await follow() } }
        .task { if Demo.screen == "live" { await demoLive() } }
        // Once a turn ends on a message from Claude, ask for its choices
        .task(id: asksKey) { await loadAsks() }
        .onChange(of: agent?.queued) { reconcile() }
        .onAppear {
            store.visible = agentID
            if Demo.screen == "busy" { store.drafts[agentID] = "Can you **also** add a `test` for:\n- the drop\n- the reconnect" }
        }
        .onDisappear {
            if atBottom { markSeen() }
            store.visible = nil
        }
    }

    // MARK: Loading

    /// Opens at the first message you hadn't seen, or at the bottom.
    private func position() {
        divider = unseen.first?.id
        if let divider {
            atBottom = false
            // Build enough rows to reach it
            if let i = rows.firstIndex(where: { $0.id == divider }) { window = max(window, rows.count - i + 10) }
            scroll.scrollTo(id: divider, anchor: .top)
        } else {
            scroll.scrollTo(edge: .bottom)
        }
        // Reveal after this layout pass, so the jump itself is never visible. Opening at the
        // bottom means everything is read (the bottom edge already "appeared" while hidden).
        DispatchQueue.main.async {
            // Late layout (the input's height, link cards) may have moved the end: land on it
            if divider == nil { toBottom(animated: false) }
            // It all fits: what you hadn't seen is already in view, and the end with it
            if fits { atBottom = true }
            withAnimation(.easeOut(duration: 0.2)) { positioned = true }
            if atBottom { markSeen() }
        }
    }

    /// Scrolls you to a message, holding off following until it lands; then follows the end
    /// only if that's where you are.
    private func jump(to id: String) {
        jumping = true
        atBottom = false
        withAnimation(motion) { proxy?.scrollTo(id, anchor: .top) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            jumping = false
            atBottom = nearBottom
        }
    }

    private func putInputAway() {
        guard !collapsed else { return }
        typing = false
        withAnimation(motion) { collapsed = true }
    }

    private func toBottom(animated: Bool) {
        if animated {
            withAnimation(motion) { proxy?.scrollTo("end", anchor: .bottom) }
        } else {
            proxy?.scrollTo("end", anchor: .bottom)
        }
    }

    /// Near the top: build more of the rows already loaded, then fetch the page before.
    private func showOlder(_ total: Int) {
        if total > window {
            window += 40
        } else if !olderDone && messages.count >= 40 {
            Task { await loadOlder() }
        }
    }

    /// New messages fade in at the end.
    /// The sent bubble goes in the same update as its message arrives: done one after the
    /// other, both showed for a frame and the message slid back into place.
    private func append(_ new: [Message]) {
        withAnimation(motion) {
            store.messages[agentID] = messages + new
            reconcile()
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
                        if e.messages != messages { store.messages[agentID] = e.messages; reconcile() }
                        olderDone = false
                    } else if !e.messages.isEmpty {
                        append(e.messages)
                    }
                    if !positioned && messages.isEmpty { positioned = true } // an empty chat
                }
            } catch {}
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 8)
        }
    }

    /// Prepends the page before. The scroll position stays on the message you were reading.
    private func loadOlder() async {
        guard !loadingOlder, let first = messages.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        guard let older = try? await API(host: host).messages(agentID, before: first) else { return }
        if older.isEmpty { olderDone = true; return }
        window += older.count
        store.messages[agentID] = older + messages
    }

    private func markSeen() {
        if positioned, let last = messages.last(where: { $0.role != "tool" }) { store.markSeen(agentID, last.id) }
    }

    // MARK: Sending

    /// Failed replies agentd holds that this chat isn't already showing.
    private var failed: [(text: String, item: Outgoing)] {
        let shown = Set(outbox.map(\.text))
        return (agent?.failed ?? []).filter { !shown.contains($0) }
            .map { ($0, Outgoing(text: $0, phase: .failed("It didn't reach Claude after 3 tries"), before: 0)) }
    }

    /// Everything waiting for the turn to end, oldest first: what you sent from here, then
    /// what agentd holds from elsewhere (or from before you opened the chat).
    private var queue: [Queued] {
        let mine = outbox.filter(\.waiting).map { Queued(text: $0.text, sending: $0.phase == .sending) }
        let shown = Set(outbox.map(\.text))
        return mine + (agent?.queued ?? []).filter { !shown.contains($0) }.map { Queued(text: $0, sending: false) }
    }

    private func cancel(_ q: Queued) async {
        if let item = outbox.first(where: { $0.text == q.text }) {
            await remove(item)
        } else {
            do { try await API(host: host).unqueue(agentID, q.text) } catch { self.error = "Already sent" }
        }
    }

    private func retryHeld(_ text: String) async {
        do { try await API(host: host).retry(agentID, text) } catch { self.error = error.localizedDescription }
    }

    private func send(_ text: String) {
        guard !text.isEmpty, canSend else { return }
        let item = Outgoing(text: text, phase: .sending, before: count(text), queuing: agent?.busy == true)
        withAnimation(motion) { outbox.append(item) }
        Task { await deliver(item.id) }
    }

    private func deliver(_ id: UUID) async {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[i].phase = .sending
        let text = outbox[i].text
        if Demo.screen != nil { set(id, outbox[i].queuing ? .queued : .delivered); return }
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

    /// The message choices would answer, once the turn is over: Claude's, and the latest.
    private var asksKey: String? {
        guard agent?.busy != true, let last = messages.last(where: { $0.role != "tool" }), last.role == "assistant" else { return nil }
        return last.id
    }

    private func loadAsks() async {
        if Demo.screen == "asks" { asks = Demo.asks; return }
        guard let key = asksKey, canSend, Demo.screen == nil else {
            withAnimation(motion) { asks = nil }
            return
        }
        if asks?.message == key { return }
        withAnimation(motion) { asks = nil }
        if let a = try? await API(host: host).asks(agentID), a.message == key, !a.questions.isEmpty, asksKey == key {
            withAnimation(motion) { asks = a }
        }
    }

    private func permit(_ choice: Choice) async {
        do { try await API(host: host).permit(agentID, choice.id) } catch { self.error = error.localizedDescription }
    }

    private func stop() async {
        do { try await API(host: host).stop(agentID) } catch { self.error = error.localizedDescription }
    }

    /// Drops replies that reached the transcript, and marks queued ones agentd has sent.
    private func reconcile() {
        let queued = agent?.queued ?? []
        outbox.removeAll { count($0.text) > $0.before }
        // The state stream can lag the send's answer, so "not in agentd's queue" only means
        // delivered once it has been in it
        for i in outbox.indices where outbox[i].phase == .queued {
            if queued.contains(outbox[i].text) {
                outbox[i].listed = true
            } else if outbox[i].listed {
                outbox[i].phase = .delivered
            }
        }
    }

    private func set(_ id: UUID, _ phase: Outgoing.Phase) {
        if let i = outbox.firstIndex(where: { $0.id == id }) { outbox[i].phase = phase }
        reconcile()
    }

    private func count(_ text: String) -> Int {
        messages.filter { $0.role == "user" && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == text }.count
    }

    // MARK: Demo

    /// `-demo live` for CI frames: send a reply, Claude works and stops, replies at the
    /// bottom (followed), then replies again while you're scrolled up (the pill).
    private func demoLive() async {
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        let text = "Run it again, **twice**"
        await wait(1.5)
        store.drafts[agentID] = text
        await wait(1.5)
        store.drafts[agentID] = nil
        send(text)
        await wait(1)
        append([Message(id: "d1", role: "user", text: text)])
        store.demoBusy(true)
        append([Message(id: "d2", role: "tool", text: "Bash: Run the test twice")])
        await wait(1)
        let queued = "And add a log line"
        send(queued) // mid-turn: waits in the queue
        await wait(0.6)
        withAnimation(motion) { queueOpen = true }
        await wait(1.2)
        withAnimation(.snappy(duration: 0.22)) { queueOpen = false }
        await wait(0.4)
        append([Message(id: "d3", role: "tool", text: "Read: StoreTests.swift")])
        await wait(1.5)
        store.demoBusy(false)
        append([Message(id: "d3b", role: "user", text: queued)])
        await wait(0.5)
        append([Message(id: "d4", role: "assistant", text: "Both runs passed. The race is gone.")])
        await wait(1.5)
        jump(to: rows.first?.id ?? "end")
        await wait(1)
        append([Message(id: "d5", role: "assistant", text: "Also tidied the test helper.")])
    }
}

/// The floating input: the current task latched on top, then the reply box. Its own view,
/// so typing only redraws the input, never the chat.
struct ChatInput: View {
    @Environment(Store.self) private var store
    let agentID: String
    let agent: Agent?
    /// What's running now, shown in the strip until it's done.
    let steps: [Message]
    let queue: [Queued]
    let asks: Asks?
    /// The chat's visible height above the input: the open queue fits in it, scrolling beyond
    let room: CGFloat
    let host: Host
    let link: Reach
    let error: String?
    @Binding var collapsed: Bool
    @Binding var typing: Bool
    @Binding var stripOpen: Bool
    @Binding var queueOpen: Bool
    let send: (String) -> Void
    let stop: () -> Void
    let cancel: (Queued) -> Void
    let permit: (Choice) -> Void
    /// Your picks in the answer card: question -> chosen options
    @State private var picks: [Int: Set<Int>] = Demo.screen == "asks" ? [0: [0], 2: [1]] : [:]
    /// The message whose choices you hid
    @State private var hidden: String?
    @State private var queueHeight: CGFloat = 0
    /// A reply you just queued, warping from the reply box into the clock.
    @State private var flying: Flight?
    @Namespace private var flight

    struct Flight: Equatable {
        let id = UUID()
        let text: String
        var landed = false
    }

    private var canSend: Bool { link == .online }
    private var draft: Binding<String> {
        Binding(get: { store.drafts[agentID] ?? "" },
                set: { store.drafts[agentID] = $0.isEmpty ? nil : $0 })
    }
    private var placeholder: String {
        if agent == nil { return "Reply to resume" }
        return agent?.busy == true ? "Queue a reply" : "Reply"
    }

    var body: some View {
        GlassEffectContainer(spacing: gutter) {
            VStack(spacing: gutter) {
                // The current task, with the queue beside it (above the send button)
                if let agent, agent.busy || agent.todos?.contains(where: { $0.status != "completed" }) == true {
                    HStack(spacing: gutter) {
                        ActivityStrip(agent: agent, steps: steps, open: $stripOpen, canStop: canSend, stop: stop)
                        if !queue.isEmpty { queueButton }
                    }
                    .overlay(alignment: .topTrailing) { openQueue }
                    .transition(.opacity.combined(with: .scale(0.97, anchor: .bottom)))
                } else if !queue.isEmpty {
                    HStack { Spacer(); queueButton }
                        .overlay(alignment: .topTrailing) { openQueue }
                }
                // Claude is waiting for permission: its choices, one tap
                if let choices = agent?.permit, !choices.isEmpty, canSend {
                    PermitRow(choices: choices, permit: permit)
                        .transition(.opacity.combined(with: .scale(0.97, anchor: .bottom)))
                }
                // Claude's last message asks something: its choices
                if let asks = shownAsks {
                    AnswerCard(asks: asks, picks: $picks, dismiss: { withAnimation(motion) { hidden = asks.message } })
                        .transition(.opacity.combined(with: .scale(0.97, anchor: .bottom)))
                }
                // The machine's state lives in the header only; here, sending just locks
                if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if collapsed { collapsedPill } else { replyRow }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, gutter)
        }
        // A reply being queued, above the glass
        .overlay { if let flying { ghost(flying) } }
        .onChange(of: queue.count) { old, new in
            if new > old, let q = queue.last, q.sending { launch(q.text) }
        }
        // The queue's count, on the clock's corner and above its glass
        .overlayPreferenceValue(BadgeAnchor.self) { anchor in
            GeometryReader { g in
                if let anchor, !queue.isEmpty {
                    Text("\(queue.count)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                        .padding(.horizontal, 5)
                        .frame(minWidth: 18, minHeight: 18)
                        // Glass itself, so it's drawn in the glass layer too, and after the clock:
                        // on a device a plain badge still ended up under the clock's glass
                        .glassEffect(.regular.tint(.accentColor), in: Capsule())
                        .position(g[anchor])
                        .offset(x: -3, y: 3)
                        .allowsHitTesting(false)
                        .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .onChange(of: asks?.message) { picks = [:] } // new choices, fresh picks
        .animation(motion, value: agent?.busy)
        .animation(motion, value: agent?.permit)
        .animation(motion, value: shownAsks)
        .animation(motion, value: collapsed)
        .animation(motion, value: queue)
        .animation(motion, value: canSend)
    }

    /// The queue: a clock with its count as a badge; tap to open its bubbles.
    private var queueButton: some View {
        let line = MarkdownEditor.lineHeight
        return Button {
            withAnimation(.snappy(duration: 0.22)) { queueOpen.toggle() }
        } label: {
            // The glass is fixed to the clock's own square, so the clock always sits dead
            // centre. Catching a reply is the clock's bounce and the badge's roll; scaling the
            // glass made it bulge into the strip's glass and drift off the clock.
            Image(systemName: "clock")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .symbolEffect(.bounce, value: queue.count)
                .frame(width: line, height: line)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: Circle())
        }
        .buttonStyle(.plain)
        .matchedGeometryEffect(id: "clock", in: flight, isSource: true)
        // The count badge is drawn outside the glass container (see body): glass draws over
        // anything layered inside it. This marks where it goes.
        .anchorPreference(key: BadgeAnchor.self, value: .topTrailing) { $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(queue.count) queued")
    }

    /// The open queue, floating just above the row it opens from (the strip included), so it
    /// never covers the strip and never moves the input.
    @ViewBuilder private var openQueue: some View {
        // A zero-height line along the row's top edge; the list hangs upward from it
        Color.clear.frame(height: 0)
            .overlay(alignment: .bottomTrailing) {
                if queueOpen {
                    // As tall as it needs, up to the room above (less with the keyboard up);
                    // past that it scrolls, opening at the newest (nearest the button)
                    ScrollView {
                        QueueList(queue: queue, cancel: cancel)
                            .frame(width: 300, alignment: .trailing)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { queueHeight = $0 }
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                    .defaultScrollAnchor(.bottom)
                    .frame(width: 300, height: max(0, min(queueHeight, room - 2 * gutter)))
                    .padding(.bottom, gutter)
                    .transition(.opacity.combined(with: .scale(0.85, anchor: .bottomTrailing)))
                }
            }
    }

    /// The answer card, unless you hid it, put the input away, or Claude is busy again.
    private var shownAsks: Asks? {
        guard let asks, !asks.questions.isEmpty, asks.message != hidden, !collapsed, agent?.busy != true else { return nil }
        return asks
    }

    private var replyRow: some View {
        // Your picks first, then whatever you typed
        let typed = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let picked = shownAsks?.reply(picks) ?? ""
        let text = [picked, typed].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return ReplyBox(text: draft, focused: $typing, placeholder: picked.isEmpty ? placeholder : "Add a note (optional)",
                        enabled: canSend && !text.isEmpty,
                        label: agent?.busy == true ? "Queue" : "Send",
                        action: {
                            draft.wrappedValue = ""
                            picks = [:]
                            send(text)
                        },
                        icon: {
                            Image(systemName: canSend ? (agent?.busy == true ? "text.append" : "arrow.up") : "lock.fill")
                                .contentTransition(.symbolEffect(.replace))
                        })
            .matchedGeometryEffect(id: "box", in: flight, isSource: true)
            .transition(.blurReplace)
    }

    /// Queuing a reply: a see-through copy lifts off the box and shrinks into the clock,
    /// which pops as it lands. Only for what you just queued here.
    private func launch(_ text: String) {
        let f = Flight(text: text)
        flying = f
        // Next pass: the clock exists by then (it appears with the first queued reply)
        DispatchQueue.main.async {
            withAnimation(.smooth(duration: 0.4)) { flying?.landed = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            if flying?.id == f.id { flying = nil }
        }
    }

    private func ghost(_ f: Flight) -> some View {
        Text(inlineMarkdown(f.text))
            .lineLimit(1)
            .minimumScaleFactor(0.2)
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: f.landed ? .center : .leading)
            .background(Color.accentColor.opacity(0.18), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1))
            .matchedGeometryEffect(id: f.landed ? "clock" : "box", in: flight, properties: .frame, isSource: false)
            .opacity(f.landed ? 0 : 1)
            .allowsHitTesting(false)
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
        .transition(.blurReplace)
        .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { g in
            if g.translation.height < -20 { collapsed = false; typing = true }
        })
    }
}

/// Where the queue's count badge goes: the clock's top-right corner.
struct BadgeAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGPoint>? = nil
    static func reduce(value: inout Anchor<CGPoint>?, nextValue: () -> Anchor<CGPoint>?) { value = value ?? nextValue() }
}

/// The open queue: each waiting reply as a bubble, cancelled with its ×.
struct QueueList: View {
    let queue: [Queued]
    let cancel: (Queued) -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: gutter) {
            ForEach(queue) { q in
                HStack(spacing: 8) {
                    if q.sending {
                        ProgressView().controlSize(.small)
                    } else {
                        Button { cancel(q) } label: {
                            Image(systemName: "xmark.circle.fill").font(.title3)
                                .symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel")
                    }
                    // The same bubble as a sent message
                    UserBubble(text: q.text, tint: .accentColor)
                        .lineLimit(4)
                        .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = q.text }
                            if !q.sending {
                                Button("Cancel", systemImage: "xmark.circle", role: .destructive) { cancel(q) }
                            }
                        }
                }
                // Quick and slight: in from the right, out the same way (cancelled or sent)
                .transition(.scale(0.85, anchor: .trailing).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.22), value: queue)
    }
}

/// The current turn, latched onto the input: what Claude is doing, progress, and Stop. Tap
/// it for the steps so far and the todo list.
struct ActivityStrip: View {
    let agent: Agent
    let steps: [Message]
    @Binding var open: Bool
    let canStop: Bool
    let stop: () -> Void

    private var todos: [Todo] { agent.todos ?? [] }
    private var waiting: Bool { agent.status == "waiting" }
    private var expandable: Bool { !steps.isEmpty || !todos.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if expandable { withAnimation(motion) { open.toggle() } }
                } label: {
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
                            if let a = agent.activity ?? steps.last?.text, !a.isEmpty {
                                Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    .contentTransition(.interpolate)
                            }
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 4) {
                            if agent.total > 0 {
                                Text("\(agent.done)/\(agent.total)").font(.caption.monospacedDigit().weight(.semibold))
                            }
                            if expandable {
                                Image(systemName: "chevron.up").font(.caption2.weight(.bold))
                                    .rotationEffect(.degrees(open ? 180 : 0))
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(expandable ? "Shows the steps and todos" : ""))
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
                VStack(alignment: .leading, spacing: 10) {
                    if !steps.isEmpty { Timeline(items: TimelineItem.steps(steps, running: agent.busy), column: 22, spacing: 10) }
                    if !steps.isEmpty && !todos.isEmpty { Divider() }
                    if !todos.isEmpty { Timeline(items: TimelineItem.todos(todos), column: 22, spacing: 10) }
                }
                .transition(.unfold)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(waiting ? .regular.tint(.orange.opacity(0.25)).interactive() : .regular.interactive(),
                     in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(motion, value: agent.activity)
        .animation(motion, value: agent.done)
        .animation(motion, value: steps.count)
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

    // Laid out exactly like the message it becomes (same bubble, same margins), so landing
    // in the transcript swaps one for the other with nothing moving. Only failure adds a line.
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 48)
                UserBubble(text: item.text, tint: tint)
                    .opacity(item.phase == .sending ? 0.6 : 1)
                    .animation(motion, value: item.phase)
            }
            if case .failed(let why) = item.phase {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                    Text("Not sent").help(why)
                    Button("Retry", action: retry)
                    Button("Delete", role: .destructive, action: remove)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .buttonStyle(.borderless)
            }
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

    var body: some View {
        switch row.role {
        case "user":
            HStack {
                Spacer(minLength: 48)
                UserBubble(text: row.messages[0].text, tint: .accentColor)
                    .contextMenu {
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.messages[0].text }
                    }
            }
        case "tools":
            ToolsView(tools: row.messages)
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
        Text(inlineMarkdown(text))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// Finished tool calls ("Bash: Run tests") folded into "N steps", expandable. Colours follow
/// TaskState everywhere: finished steps are done (grey), whether one or many.
struct ToolsView: View {
    let tools: [Message]
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                // A single step has nothing to unfold (not .disabled: that would grey it twice)
                if tools.count > 1 { withAnimation(motion) { open.toggle() } }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: TaskState.done.symbol).foregroundStyle(TaskState.done.tint)
                        .frame(width: 14, alignment: .trailing)
                    Text(tools.count == 1 ? tools[0].text : "\(tools.count) steps · \(tools.last?.text ?? "")")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if tools.count > 1 {
                        Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .font(.caption)
                .foregroundStyle(TaskState.done.color)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            if open {
                // Under the pill's tick and text: same 10pt inset, 14pt column, 6pt gap
                Timeline(items: TimelineItem.steps(tools, running: false), column: 14, spacing: 6)
                    .padding(.leading, 10).padding(.top, 2)
                    .transition(.unfold)
            }
        }
    }

}

/// One step or todo in a Timeline.
struct TimelineItem: Identifiable {
    let id: String
    let text: String
    let state: TaskState

    /// Tool steps: all done, but the last while it runs.
    static func steps(_ tools: [Message], running: Bool) -> [TimelineItem] {
        tools.enumerated().map { i, t in
            TimelineItem(id: t.id, text: t.text, state: running && i == tools.count - 1 ? .active : .done)
        }
    }

    static func todos(_ todos: [Todo]) -> [TimelineItem] {
        todos.enumerated().map { i, t in TimelineItem(id: "\(i)", text: t.text, state: TaskState(t.status)) }
    }
}

/// Steps and todos as a timeline: a marker per item (a green tick when done, a pulsing ring
/// while active, a hollow circle before it starts) joined by a thin line, then the text.
struct Timeline: View {
    let items: [TimelineItem]
    /// The heading's icon column and its gap to the text: markers sit right-aligned in that
    /// column and the text starts where the heading's text does.
    var column: CGFloat = 15
    var spacing: CGFloat = 8
    private let glyph: CGFloat = 13 // a caption-size marker
    private let gap: CGFloat = 9
    /// Rows slide in from the left one after another, quick and slight, so a long list
    /// unfolds in place instead of sweeping over what's around it.
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                let last = i == items.count - 1
                HStack(alignment: .firstTextBaseline, spacing: spacing) {
                    Image(systemName: item.state.symbol)
                        .foregroundStyle(item.state.tint)
                        .symbolEffect(.pulse, isActive: item.state == .active)
                        .frame(width: column, alignment: .trailing)
                    Text(item.text)
                        .foregroundStyle(item.state == .active ? AnyShapeStyle(.primary) : AnyShapeStyle(item.state.color))
                        .fontWeight(item.state == .active ? .semibold : .regular)
                        .lineLimit(2)
                }
                .font(.caption)
                .opacity(revealed ? 1 : 0)
                .offset(x: revealed ? 0 : -8)
                .animation(.smooth(duration: 0.2).delay(0.03 + min(Double(i) * 0.02, 0.12)), value: revealed)
                .padding(.bottom, last ? 0 : gap)
                // The line down to the next marker
                .background(alignment: .topLeading) {
                    if !last {
                        Capsule().fill(.quaternary)
                            .frame(width: 1.5)
                            .padding(.top, glyph + 3)
                            .padding(.bottom, 1)
                            .padding(.leading, column - glyph / 2 - 0.75) // under the marker's centre
                    }
                }
            }
        }
        .animation(motion, value: items.map(\.state))
        .onAppear { revealed = true }
    }
}

extension AnyTransition {
    /// For a list that unfolds: its rows animate themselves in (Timeline); going away is a
    /// quick fade.
    static var unfold: AnyTransition {
        .asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.12)))
    }
}

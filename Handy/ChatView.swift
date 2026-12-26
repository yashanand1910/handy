import OSLog
import SwiftUI
import UIKit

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
/// The offset in 8pt steps and whether the very end is in view: enough to see you scroll up.
private struct ScrollStep: Equatable {
    let y: Int
    let end: Bool
}

struct ScrollEdges: Equatable {
    let top: Bool
    let bottom: Bool // near enough that you're "at the bottom": following, no pill
    let end: Bool // the very end is in view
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
    /// You're following the end. Only your own scrolling changes it: any scroll up stops it,
    /// coming back to the end resumes it. Anything else that pushes the end out of view (a
    /// message, the input, the task strip) is undone.
    @State private var atBottom = true
    /// The end of the chat is on screen right now, measured (atBottom is what you intend:
    /// following; this is what's true). The bubble shows whenever it isn't.
    @State private var nearBottom = true
    /// The very end is in view. Following but short of it, a new message brings you all the way.
    @State private var atEnd = true
    /// The chat is scrolling you somewhere itself (to the first new reply): following the
    /// end waits until it lands, or it would pull you straight back down.
    @State private var jumping = false
    /// An animated scroll to the end is already on its way (see toBottom)
    @State private var scrollPending = false
    /// The whole chat fits on screen, so nothing in it is out of view.
    @State private var fits = false
    @State private var userScrolling = false
    /// The chat is in a scroll: yours, or an animated one (a tap on the status bar)
    @State private var moving = false
    /// Your finger is on the chat (not momentum), for "drag down puts the input away".
    @State private var dragging = false
    /// The queue's bubbles are open over a blurred chat.
    @State private var queueOpen = false
    /// Tap-to-answer choices for Claude's last message, when it asks something.
    @State private var asks: Asks?
    /// You just sent a reply to an idle session: the strip shows at once, so the input
    /// changes height one time (with your bubble) instead of again when agentd catches up.
    @State private var starting = false
    /// A turn is on (or just ended). Its state and its messages come over separate streams,
    /// so the end ("idle") can land before the reply: see finishing.
    @State private var turnOpen = false
    /// The status bar plus the title bar, measured from the chat (for the open queue's room).
    @State private var headerHeight: CGFloat = 0
    /// The chat's visible height, between the header and the input (less with the keyboard up).
    @State private var room: CGFloat = 400
    /// Scrolls on command. ScrollPosition can't: setting it to the edge it already holds is
    /// no change, so "back to the bottom" silently did nothing after the first time.
    @State private var proxy: ScrollViewProxy?
    /// The UIScrollView under the chat, only to stop a fling (see halt).
    @State private var flinger: UIScrollView?
    @State private var olderDone = false
    /// How many messages the chat opened with: at least a page, more if a page didn't fill
    /// the screen. Back at the bottom, the older ones scrolling up loaded go down to this.
    @State private var opened = 80
    /// The chat is shorter than the space between the header and the input.
    @State private var short = false
    /// Near the top of what's built: an older page that lands then is built right away (the
    /// scroll edges don't change when it lands, so nothing else would build it).
    @State private var nearTop = false
    /// Holds what you're reading in place while rows are built above it (see PrependHold)
    @State private var hold = PrependHold()
    @State private var loadingOlder = false
    @State private var collapsed = false
    @State private var typing = false
    @State private var stripOpen = false
    /// The oldest message on screen: rows from its row onwards are built, and scrolling to
    /// the top moves it back. It's a fixed point, not "the newest N": a new message at the
    /// end must never drop a row off the top (that slid the whole chat as it arrived).
    @State private var topMessage: String?
    /// The one source of scrolling. It follows the message you scrolled to, so rows added
    /// above (older pages) don't move what you're reading.
    @State private var scroll = ScrollPosition(edge: .bottom)

    private var host: Host { store.host(named: route.host.name) ?? route.host }
    private var agentID: String { route.id }
    private var agent: Agent? { store.states[host.name]?.sessions.first { $0.id == agentID } }
    private var messages: [Message] { store.messages[agentID] ?? [] }
    /// The machine whose details are open (the info button by its status).
    @State private var infoHost: Host?
    /// Switching models: the one asked for until the session reports it, and the full list
    @State private var switching: String?
    @State private var choosingModel = false
    @State private var modelError: String?
    @State private var linksOpen = false
    /// For the link rail's stacks: what agentd found the session is about (what you said, what
    /// its commands did, its branch), ranked
    private var mainLinks: [URL] { tracked((agent?.links ?? []).compactMap(URL.init(string:))) }
    /// Links removed here, before agentd says so
    @State private var removed: Set<String> = []
    private func tracked(_ urls: [URL]) -> [URL] {
        let gone = removed.union((agent?.unlinked ?? []).compactMap(URL.init(string:)).map(LinkCache.key))
        return gone.isEmpty ? urls : urls.filter { !gone.contains(LinkCache.key($0)) }
    }
    private func unlink(_ url: URL) {
        let key = LinkCache.key(url)
        _ = withAnimation(motion) { removed.insert(key) }
        Task {
            do {
                try await API(host: host).unlink(agentID, url)
            } catch {
                _ = withAnimation(motion) { removed.remove(key) }
                self.error = error.localizedDescription
            }
        }
    }
    /// Every link in the chat's text, newest first, for the rail's panel
    private var links: [URL] {
        var seen = Set<URL>()
        return tracked(messages.reversed().flatMap { LinkCache.links(in: $0.text) }.filter { seen.insert($0).inserted })
    }
    private var link: Reach { store.link(host) }
    private var canSend: Bool { link == .online && !locked }

    /// Now, as far as the lock goes: moved on at the reset, so the box unlocks by itself
    @State private var now = Date()
    /// The block (its time) you got past with Retry or another model, before agentd says so
    @State private var unblocked: Int?
    /// A plan's limit stopped it and hasn't reset: only Retry or another model sends
    private var locked: Bool {
        guard let b = agent?.blocked, unblocked != b.at else { return false }
        return b.locked(at: now)
    }

    /// The models it can go on with now: the ones most like the one that was refused
    /// (Catalog.similar), on plans with room. The model menu and the picker suggest the same.
    private var alternatives: [Catalog.Entry] {
        guard let b = agent?.blocked else { return [] }
        let full = store.fullPlans.union([b.plan])
        let similar = store.catalog?.similar(to: b.model ?? currentModel ?? "", without: full) ?? []
        if !similar.isEmpty { return similar }
        // A model the catalog doesn't know: the best that has room
        return Array((store.catalog?.models ?? []).filter { !full.contains($0.plan) }.prefix(4))
    }

    /// The models most like the one it's on, for the model menu (Catalog.similar)
    private var similarModels: [Catalog.Entry] {
        guard let current = currentModel else { return [] }
        return store.catalog?.similar(to: current, without: store.fullPlans, limit: 5) ?? []
    }

    /// Goes on past the block: on another model (switched first), or the same one (Retry).
    private func continueBlocked(on model: String? = nil) async {
        guard let b = agent?.blocked else { return }
        if let model {
            modelError = nil
            await switchModel(model)
            guard modelError == nil else { return }
        }
        withAnimation(motion) { unblocked = b.at }
        send("Continue.")
    }

    private func setAutoResume(_ on: Bool) async {
        do { try await API(host: host).setAutoResume(agentID, on) } catch { self.error = error.localizedDescription }
    }
    private var title: String { agent?.name ?? route.title ?? "Session" }
    /// Claude's replies you haven't seen, for the pill.
    private var unseenReplies: [Message] { unseen.filter { $0.role == "assistant" } }

    /// Messages after the last one you saw (tool lines don't count).
    private var unseen: [Message] {
        guard let seen = store.seen[agentID], let i = messages.lastIndex(where: { $0.id == seen }) else { return [] }
        return messages[(i + 1)...].filter { $0.role != "tool" }
    }

    /// The turn just ended but its reply hasn't streamed in yet: the strip stays (as working)
    /// until it lands, so the strip leaving and the reply appearing are one change, not two.
    private var finishing: Bool {
        guard turnOpen, let agent, !agent.busy, let last = agent.last else { return false }
        return !messages.contains { $0.id == last }
    }

    /// The steps Claude is running right now. They live in the strip above the input, and
    /// join the chat once the turn moves on.
    private func running(_ rows: [Row]) -> Row? {
        (agent?.busy == true || finishing) && rows.last?.role == "tools" ? rows.last : nil
    }

    /// The model the session is on: the one you just chose, else the one it reports.
    private var currentModel: String? { switching ?? agent?.modelId }

    /// The session's model in the title, as a menu: your plans' best models to switch to, and
    /// every model ranked. A switch applies from the next turn.
    private var modelMenu: some View {
        let name = currentModel.flatMap { store.model($0)?.name } ?? agent?.model ?? "Model"
        // Like the one it's on first; with nothing to compare (a model the catalog doesn't
        // know), your plans' best
        let similar = similarModels
        let plans = similar.isEmpty ? Array((store.catalog?.models ?? []).filter(\.onPlan).prefix(6)) : similar
        let current = currentModel.flatMap { store.model($0) }
        return Menu {
            Section(similar.isEmpty ? "Model for the next turn" : "Similar to \(name)") {
                ForEach(plans) { m in
                    Button {
                        Task { await switchModel(m.id) }
                    } label: {
                        if isCurrent(m) {
                            Label(m.name, systemImage: "checkmark")
                        } else {
                            Text(m.name)
                        }
                        Text(similar.isEmpty ? m.payer : m.note(vs: current))
                    }
                }
            }
            Button("All models…", systemImage: "chart.bar.xaxis") { choosingModel = true }
            if agent?.frontend == "handy" { effortMenu }
        } label: {
            HStack(spacing: 2) {
                Text("· \(name)")
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }
            .contentShape(Rectangle())
            .opacity(switchPending ? 0.5 : 1)
        }
        .menuOrder(.fixed)
        .environment(\.machine, host)
        // The session reports a model: the switch went through (or nvim chose another)
        .onChange(of: agent?.modelId) { withAnimation(motion) { switching = nil } }
    }

    /// How hard it thinks from the next turn, for any model (agentd's sessions only).
    private var effortMenu: some View {
        Menu {
            ForEach(Self.efforts, id: \.self) { e in
                Button {
                    Task { await setEffort(e) }
                } label: {
                    if e == agent?.effort {
                        Label(e.capitalized, systemImage: "checkmark")
                    } else {
                        Text(e.capitalized)
                    }
                }
            }
        } label: {
            Label("Effort", systemImage: "gauge.with.dots.needle.50percent")
            Text(agent?.effort?.capitalized ?? "Default")
        }
    }

    private static let efforts = ["low", "medium", "high", "xhigh", "max"]

    private func setEffort(_ effort: String) async {
        do {
            try await API(host: host).setEffort(agentID, effort)
        } catch {
            modelError = error.localizedDescription
        }
    }

    private func isCurrent(_ m: Catalog.Entry) -> Bool {
        if let currentModel { return m.id == currentModel }
        return m.name == agent?.model
    }

    private var switchPending: Bool {
        guard let switching else { return false }
        return switching != agent?.modelId
    }

    /// The model new sessions start on, which a closed one resumes on unless you pick another
    @AppStorage("model") private var newModel = "default"
    @State private var resumePick: String?
    private var resumeModel: String { resumePick ?? newModel }

    private func switchModel(_ model: String) async {
        guard model != currentModel, model != "default" else { return }
        withAnimation(motion) { switching = model }
        do {
            try await API(host: host).setModel(agentID, model)
        } catch {
            withAnimation(motion) { switching = nil }
            modelError = error.localizedDescription
        }
    }

    var body: some View {
        let rows = self.rows
        let current = running(rows)
        let settled = current == nil ? rows : Array(rows.dropLast())
        let start = firstShown(settled)
        let shown = Array(settled[start...])
        // Scrolled up: a way back down, which also counts Claude's replies you haven't seen
        let pill = positioned && !nearBottom
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: rows keep their measured heights, so scrolling up never re-lays out
                // what's above you. Only the rows from topMessage on are built.
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(shown) { row in
                        if row.id == divider { NewDivider() }
                        RowView(row: row, asks: row.id == liveAsks?.message ? liveAsks : nil, picks: picks, answers: answers)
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
                .background(EnclosingScrollView { flinger = $0; hold.attach($0) })
                .edgeMargin()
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
                // Near: the end is less than a quarter of the visible chat below it (about 150pt
                // on a phone, more on an iPad, less with the keyboard up)
                let gap = g.contentSize.height - visibleBottom
                // At the top: what's above comes once you're there (and at rest, see showOlder)
                return ScrollEdges(top: g.contentOffset.y + g.contentInsets.top < 40,
                                   bottom: gap <= max(60, g.containerSize.height / 4), end: gap <= 2)
            } action: { _, edges in
                if Demo.screen != nil { layoutLog.notice("scroll edges top \(edges.top) bottom \(edges.bottom) following \(atBottom)") }
                if nearBottom != edges.bottom { nearBottom = edges.bottom }
                if atEnd != edges.end { atEnd = edges.end }
                if jumping { return }
                if edges.end { resumeFollowing() }
                if edges.bottom { markSeen() }
                if nearTop != edges.top { nearTop = edges.top }
                if edges.top && positioned { showOlder(settled, from: start) }
            }
            .onScrollPhaseChange { _, phase, context in
                moving = phase != .idle
                // Came to rest just short of the end: that's the end
                let g = context.geometry
                if phase == .idle && !jumping && g.contentSize.height - g.visibleRect.maxY + g.contentInsets.bottom <= 40 {
                    resumeFollowing()
                }
                userScrolling = phase == .interacting || phase == .decelerating
                dragging = phase == .interacting
                // Came to rest at the top (after the bounce): now the rows above come in
                if phase == .idle && nearTop && positioned && !jumping { showOlder(settled, from: start) }
            }
            // Scrolling up stops following: from then on nothing moves you.
            // Dragging the chat down (back through it) also puts the input away.
            // (In 8pt steps: this runs while you scroll, and needn't on every frame)
            .onScrollGeometryChange(for: ScrollStep.self) { g in
                ScrollStep(y: Int(g.contentOffset.y / 8),
                           end: g.contentSize.height - g.visibleRect.maxY + g.contentInsets.bottom <= 2)
            } action: { old, new in
                guard new.y < old.y else { return }
                if moving && !jumping && !new.end { atBottom = false }
                if dragging { putInputAway() }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.top } action: { _, top in headerHeight = top }

            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentSize.height <= g.containerSize.height // the height between the header and the input
            } action: { _, f in fits = f }
            // Shorter than the screen, measured as laid out (the UIKit scroll view isn't found yet then)
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentSize.height > 0 && g.contentSize.height < g.containerSize.height
            } action: { _, s in short = s }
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
        // Scrolled to the very start of what's here while the page before is still coming: a
        // spinner over the top, outside the chat's layout, so nothing in it moves
        // (Its animation on the spinner alone: on the whole view, it animated the page coming in
        // with it, and the chat slid down as the rows grew)
        .overlay(alignment: .top) {
            ZStack {
                if loadingOlder && positioned && firstShown(rows) == 0 {
                    ProgressView().padding(.top, headerHeight + 8).transition(.opacity)
                }
            }
            .animation(motion, value: loadingOlder)
        }
        // The chat's PRs, tickets and runs float under the bar's buttons (under the queue's blur)
        .overlay {
            let main = mainLinks, links = self.links
            ZStack {
                if positioned && !(main.isEmpty && links.isEmpty) {
                    LinkRail(main: main, links: links, open: $linksOpen, remove: unlink)
                        .transition(.scale(0.6, anchor: .topTrailing).combined(with: .opacity))
                }
            }
            .animation(motion, value: positioned && !(main.isEmpty && links.isEmpty))
            .onChange(of: main.isEmpty && links.isEmpty) { _, none in if none { linksOpen = false } }
        }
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
            .edgeMargin(.leading)
            .padding(.bottom, gutter)
            .animation(motion, value: unseenReplies.count)
            .animation(motion, value: pill)
        }
        // The input floats over the chat's end: the chat scrolls on under its glass, and its
        // height (task strip, more lines, the keyboard) is the chat's bottom inset.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatInput(agentID: agentID, agent: agent, steps: current?.messages ?? [], queue: queue, asks: liveAsks, picks: picks, answers: answers,
                      showAsk: { jump(to: "ask-\($0)", anchor: .center) }, starting: starting || finishing, room: room, host: host, link: link,
                      locked: locked, alternatives: alternatives, refused: (agent?.blocked?.model).flatMap { store.model($0) },
                      continueOn: { m in Task { await continueBlocked(on: m) } }, retry: { Task { await continueBlocked() } },
                      autoResume: { on in Task { await setAutoResume(on) } }, allModels: { choosingModel = true },
                      resumeModel: Binding(get: { resumeModel }, set: { resumePick = $0 }),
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
        }
        // agentd's state changes the input's height (the strip coming and going, Stop showing
        // up, a permission row) in updates of its own, with no animation of their own. The
        // input animated itself, but the chat's offset (its bottom inset) snapped: smooth, then
        // the last few points at once. Animated here, the chat moves with the input.
        .animation(motion, value: agent?.busy)
        .animation(motion, value: agent?.inBackground)
        .animation(motion, value: agent?.permit)
        .animation(motion, value: finishing)
        .task { if Demo.screen != nil { try? await Task.sleep(for: .seconds(2)); Demo.logBars() } }
        .onAppear {
            LinkCache.source = host
            if !messages.isEmpty { position() } else if !canSend { positioned = true } // nothing to wait for
        }
        .onChange(of: messages) { old, new in
            if !positioned { position(); return }
            anchorTop(rows) // a no-op unless the list was replaced
            reconcile()
            if turnOpen && agent?.busy != true && !finishing { turnOpen = false } // the reply is in
            // At the bottom, the bottom anchor keeps the new message in view (in its own motion);
            // scrolled up, nothing moves and the pill counts it. Near the end but short of it,
            // the anchor would keep you that far short: finish the way down.
            if atBottom, new.last?.id != old.last?.id {
                markSeen()
                if !atEnd { toBottom(animated: true) }
            }
        }
        .onChange(of: queue.isEmpty) { if queue.isEmpty { withAnimation(.snappy(duration: 0.22)) { queueOpen = false } } }
        .onChange(of: outbox.count) { old, new in
            // Your own reply takes you to the end: from up the chat, a scroll; already there,
            // the bottom anchor follows it
            if new > old {
                if !atEnd { toBottom(animated: true) }
                atBottom = true
            }
        }
        // Native title and floating glass buttons; the chat blurs away under them
        .sheet(item: $infoHost) { MachineInfoView(host: $0) }
        .modifier(ModelSwitching(choosing: $choosingModel, error: $modelError, current: currentModel ?? "default",
                                 similarTo: agent?.blocked?.model ?? currentModel) { m in
            // Blocked: a model chosen here also gets it going again
            Task { if locked { await continueBlocked(on: m) } else { await switchModel(m) } }
        })
        // The lock lifts at the reset by itself (a second after, for the clocks to agree)
        .task(id: agent?.blocked?.resetsAt) {
            now = .now
            if let r = agent?.blocked?.resets, r > .now {
                try? await Task.sleep(for: .seconds(r.timeIntervalSinceNow + 1))
                withAnimation(motion) { now = .now }
            }
        }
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
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(store.dot(host))
                            .symbolEffect(.pulse, isActive: link == .connecting)
                        Text(link.label).foregroundStyle(link == .online ? AnyShapeStyle(.secondary) : AnyShapeStyle(link.color))
                            .contentTransition(.interpolate)
                        if link == .online, let ms = store.latency(host) {
                            Text("·")
                            LatencyText(ms: ms, slow: store.slow(host))
                                .transition(.opacity)
                        }
                        if agent != nil { modelMenu }
                        if agent == nil && positioned { Text("· closed") }
                        MachineInfoButton(host: host, showing: $infoHost)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .animation(motion, value: link)
                    .animation(motion, value: store.latency(host) == nil)
                }
            }
            // Both actions need a live session: a closed chat has no menu at all
            if let agent {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if agent.attach != nil {
                            Button("Jump in", systemImage: "terminal") { store.jump(agent, on: host) }
                        }
                        Button("Close session", systemImage: "xmark.circle", role: .destructive) {
                            store.close(agentID, on: host)
                            dismiss()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
        }
        .task(id: link == .online) { if link == .online && Demo.screen == nil { await follow() } }
        .task {
            if Demo.screen == "slow" && Demo.script == nil { Task { await logMotion() } }
            if Demo.screen == "live" { await demoLive() }
            if Demo.screen == "older" { await demoOlder() }
            if Demo.screen == "steps" { await demoSteps() }
            if Demo.script == "keys" { await demoKeys() }
            else if Demo.screen == "slow" { Demo.script == "fold" ? await demoFold() : await demoSlow() }
        }
        // Once a turn ends on a message from Claude, ask for its choices
        .task(id: asksKey) { await loadAsks() }
        // The choices come and go inside the message: the chat makes room in the same motion
        .animation(motion, value: liveAsks)
        .onChange(of: agent?.queued) { reconcile() }
        .onChange(of: agent?.busy, initial: true) {
            if agent?.busy == true {
                starting = false // the real strip took over
                turnOpen = true
            } else if finishing {
                Task { // the reply never came (or isn't a message): let go of the strip
                    try? await Task.sleep(for: .seconds(2))
                    if finishing { withAnimation(motion) { turnOpen = false } }
                }
            }
        }
        .onAppear {
            store.visible = agentID
            if Demo.screen == "busy" {
                store.drafts[agentID] = "Can you **also** add a `test` for:\n- the drop\n- the reconnect"
                // Three pasted photos, the newest still uploading
                store.photos[agentID] = [UIColor.systemTeal, .systemOrange, .systemPurple].enumerated().map { i, color in
                    let thumb = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 120)).image { color.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 160, height: 120)) }
                    return Photo(thumb: thumb, path: i < 2 ? "/demo/photo-\(i).jpg" : nil)
                }
            }
        }
        .onDisappear {
            if atBottom { markSeen() }
            store.visible = nil
            Task { await store.loadUsage() } // Home skipped it while the chat was open
        }
        .environment(\.machine, host) // where the bubbles' photos come from
    }

    // MARK: Loading

    /// Opens at the first message you hadn't seen, or at the bottom.
    private func position(fill: Bool = true) {
        anchorTop(rows)
        divider = unseen.first?.id
        if let divider {
            atBottom = false
            // Build enough rows to reach it
            if let i = rows.firstIndex(where: { $0.id == divider }) { anchorTop(rows, atMost: i - 10) }
            scroll.scrollTo(id: divider, anchor: .top)
        } else {
            scroll.scrollTo(edge: .bottom)
        }
        // Reveal after this layout pass, so the jump itself is never visible. Opening at the
        // bottom means everything is read (the bottom edge already "appeared" while hidden).
        DispatchQueue.main.async {
            // Shorter than the screen with more before it (a page of mostly steps): fetch the
            // page before while still hidden, and position again. Shown short, it filled
            // itself once you touched it, and the whole chat slid down.
            if fill && short && !olderDone && messages.count >= 40 {
                let count = messages.count
                Task {
                    await loadOlder()
                    // More came in: the messages' change positions again
                    if messages.count == count { position(fill: false) }
                }
                return
            }
            // Late layout (the input's height, link cards) may have moved the end: land on it
            if divider == nil { toBottom(animated: false) }
            // It all fits: what you hadn't seen is already in view, and the end with it
            if fits { atBottom = true }
            opened = max(80, messages.count)
            withAnimation(.easeOut(duration: 0.2)) { positioned = true }
            if atBottom { markSeen() }
        }
    }

    /// Scrolls you to a message, holding off following until it lands; then follows the end
    /// only if that's where you are.
    private func jump(to id: String, anchor: UnitPoint = .top) {
        jumping = true
        atBottom = false
        halt()
        withAnimation(motion) { proxy?.scrollTo(id, anchor: anchor) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            jumping = false
            atBottom = atEnd
        }
    }

    private func putInputAway() {
        guard !collapsed else { return }
        withAnimation(motion) {
            typing = false
            collapsed = true
        }
    }

    /// To the end, when you ask (the pill, sending from up the chat), or at once when the chat
    /// opens. Following the end as things change is the bottom anchor's job alone
    /// (defaultScrollAnchor for size changes): it moves in the same motion as the change. Scrolls
    /// on top of it aimed at the end mid-animation, landed short (84pt after a send) and
    /// moved the chat a second time.
    private func toBottom(animated: Bool) {
        guard animated else {
            proxy?.scrollTo("end", anchor: .bottom)
            return
        }
        guard !scrollPending else { return }
        scrollPending = true
        DispatchQueue.main.async {
            scrollPending = false
            guard atBottom else { return } // you scrolled away meanwhile
            halt()
            withAnimation(motion) { proxy?.scrollTo("end", anchor: .bottom) }
        }
    }

    /// Stops the chat where it is. A fling still running wins over an animated scrollTo, so
    /// the pill (or sending from up the chat) did nothing until the chat came to rest.
    private func halt() {
        guard let flinger, flinger.isDecelerating || flinger.isDragging else { return }
        flinger.setContentOffset(flinger.contentOffset, animated: false)
    }

    /// At the top, at rest: build the next rows already loaded above you, all at once, held so
    /// what you're reading stays put (scroll on up into them); with none left, fetch the page
    /// before (a spinner over the top meanwhile), then build it the same way. Never while your
    /// finger or a fling is moving the chat: moving the offset under a scroll made it jitter.
    private func showOlder(_ rows: [Row], from start: Int) {
        guard !userScrolling else { return }
        if start > 0 {
            // At the end, the bottom anchor already keeps it still: the hold on top of it
            // pushed the chat past its end
            if !atBottom { hold.arm() }
            topMessage = rows[max(0, start - 40)].messages.first?.id
        } else if !olderDone && messages.count >= 40 {
            Task { await loadOlder() }
        }
    }

    /// Where the built rows start: the row holding topMessage (the newest 50 until it's set).
    private func firstShown(_ rows: [Row]) -> Int {
        if let topMessage, let i = rows.firstIndex(where: { $0.messages.contains { $0.id == topMessage } }) { return i }
        return max(0, rows.count - 50)
    }

    /// Fixes the top of the built rows 50 back from the end (or earlier, to include `atMost`),
    /// unless it's already fixed on a message that's still there.
    private func anchorTop(_ rows: [Row], atMost: Int? = nil) {
        guard !rows.isEmpty else { return }
        var i = firstShown(rows)
        if let atMost { i = max(0, min(i, atMost)) }
        topMessage = rows[i].messages.first?.id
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
        var page: [Message]? = nil
        if Demo.screen == "older" || Demo.screen == "steps" { // a page from the demo's long chat, as slow as a real fetch
            try? await Task.sleep(for: .seconds(0.6))
            page = Array((Demo.screen == "steps" ? Demo.steps : Demo.older).prefix { $0.id != first }.suffix(80))
        } else {
            page = try? await API(host: host).messages(agentID, before: first)
        }
        guard let older = page else { return }
        if older.isEmpty { olderDone = true; return }
        store.messages[agentID] = older + messages // topMessage holds: what you're reading stays put
        if nearTop && !userScrolling {
            let rows = self.rows
            let settled = running(rows) == nil ? rows : Array(rows.dropLast())
            showOlder(settled, from: firstShown(settled))
        }
    }

    /// Back at the bottom: let go of the older pages scrolling up loaded, down to the
    /// messages the chat opened with. Not while a reply is on its way: its bubble leaves when its
    /// message is counted in, and fewer messages would hold it there.
    private func unloadOlder() {
        guard messages.count > opened, !loadingOlder, outbox.isEmpty else { return }
        store.messages[agentID] = Array(messages.suffix(opened))
        olderDone = false
        topMessage = nil // the newest rows again (anchorTop, as the messages change)
    }

    /// Back at the end after scrolling away. Not when older rows built over a short chat
    /// leave you at its end while following, or the two loaded and dropped a page forever.
    private func resumeFollowing() {
        guard !atBottom else { return }
        atBottom = true
        unloadOlder()
    }

    private func markSeen() {
        if positioned, let last = messages.last(where: { $0.role != "tool" }) { store.markSeen(agentID, last.id, on: host) }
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
        withAnimation(motion) {
            outbox.append(item)
            if agent != nil && agent?.busy != true { starting = true }
            // Answered (or passed over): the choices leave with the reply
            if agent?.busy != true {
                asks = nil
                store.setAnswered(nil, for: agentID, on: host)
            }
        }
        Task { await deliver(item.id) }
        Task { // if Claude never starts (the send failed), let go of the strip
            try? await Task.sleep(for: .seconds(10))
            if starting { withAnimation(motion) { starting = false } }
        }
    }

    private func deliver(_ id: UUID) async {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[i].phase = .sending
        let text = outbox[i].text
        if Demo.screen != nil { set(id, outbox[i].queuing ? .queued : .delivered); return }
        do {
            // Closed: it resumes on the model in the pill
            if agent == nil { try await API(host: host).setModel(agentID, resumeModel) }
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

    /// Your picks among the choices (question -> chosen options), and what you typed under the
    /// questions that have none. Kept in the store by the question's words, like a draft: they
    /// stay through a turn a background task starts, leaving the chat and relaunching, and
    /// carry over when the same question is asked again. Gone once you send.
    private var picks: Binding<[Int: Set<Int>]> {
        Binding(get: { asks?.picks(store.answered[agentID] ?? [:]) ?? [:] },
                set: { new in
                    guard let asks else { return }
                    store.setAnswered(asks.saving(picks: new, into: store.answered[agentID] ?? [:]).nilIfEmpty, for: agentID, on: host)
                })
    }

    private var answers: Binding<[Int: String]> {
        Binding(get: { asks?.typed(store.answered[agentID] ?? [:]) ?? [:] },
                set: { new in
                    guard let asks else { return }
                    store.setAnswered(asks.saving(typed: new, into: store.answered[agentID] ?? [:]).nilIfEmpty, for: agentID, on: host)
                })
    }

    /// What Claude's last message asks, while it's still yours to answer: not once it's busy again.
    private var liveAsks: Asks? {
        guard let asks, !asks.questions.isEmpty, agent?.busy != true, !starting, !finishing else { return nil }
        return asks
    }

    /// The message choices would answer, once the turn is over: Claude's, and the latest. Only
    /// in an open session: a closed one isn't waiting on anything.
    private var asksKey: String? {
        guard let agent, !agent.busy, let last = messages.last(where: { $0.role != "tool" }), last.role == "assistant" else { return nil }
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
    /// `-demo slow`: one send to an idle session, the way it really arrives (your bubble,
    /// the message landing, agentd saying busy a beat later, a step, the reply), with the
    /// animations slowed so each frame shows them part-way.
    /// In slow motion: a three-line draft folds the input away and back, then the task strip
    /// opens and closes its steps.
    private func demoFold() async {
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        store.drafts[agentID] = "Also check the **reconnect** path\n- after a drop\n- after a restart"
        await wait(1.5)
        putInputAway()
        await wait(3)
        withAnimation(motion) { collapsed = false }
        await wait(3)
        store.demoBusy(true)
        append([Message(id: "f1", role: "tool", text: "Bash: Run the test twice"),
                Message(id: "f2", role: "tool", text: "Read: StoreTests.swift"),
                Message(id: "f3", role: "tool", text: "Grep: lastEvent")])
        await wait(1.5)
        withAnimation(motion) { stripOpen = true }
        await wait(3)
        withAnimation(motion) { stripOpen = false }
    }

    /// `-script keys`: the input put away with the keyboard up, as a tap or a drag on the chat
    /// does, opened again (its chevron), and put away again. The keyboard and the box move as one.
    private func demoKeys() async {
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        store.drafts[agentID] = "Also check the **reconnect** path\n- after a drop\n- after a restart"
        typing = true
        await wait(2.5)
        putInputAway()
        await wait(2.5)
        withAnimation(motion) {
            collapsed = false
            typing = true
        }
        await wait(2.5)
        putInputAway()
    }

    /// `-demo slow`: the chat's offset as drawn, every frame, for layout.log. A jump shows
    /// as one big step between frames where the rest move a little each.
    private func logMotion() async {
        let start = Date()
        var last: CGFloat?
        while !Task.isCancelled && Date().timeIntervalSince(start) < 30 {
            if let s = flinger {
                let y = s.layer.presentation()?.bounds.origin.y ?? s.contentOffset.y
                if y != last {
                    let gap = s.contentSize.height + s.adjustedContentInset.bottom - s.bounds.height - y
                    layoutLog.notice("motion t \(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public) y \(Double(y), format: .fixed(precision: 1), privacy: .public) gap \(Double(gap), format: .fixed(precision: 1), privacy: .public) inset \(Double(s.adjustedContentInset.bottom), format: .fixed(precision: 1), privacy: .public) h \(Double(s.contentSize.height), format: .fixed(precision: 1), privacy: .public)")
                    last = y
                }
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// `-demo older`: scrolls up a long chat at a steady pace, logging each frame's offset and
    /// content height ("older" in layout.log). A page built above you must move the offset by
    /// as much as the height grew: anything else moved what's on screen.
    private func demoOlder() async {
        try? await Task.sleep(for: .seconds(2))
        atBottom = false // as your finger would
        let start = Date()
        while Date().timeIntervalSince(start) < 14, let s = flinger {
            let y = s.contentOffset.y, h = s.contentSize.height
            layoutLog.notice("older t \(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public) y \(Double(y), format: .fixed(precision: 1), privacy: .public) h \(Double(h), format: .fixed(precision: 1), privacy: .public) msgs \(messages.count, privacy: .public) loading \(loadingOlder, privacy: .public)")
            let top = -s.adjustedContentInset.top
            if y > top + 1 { s.setContentOffset(CGPoint(x: 0, y: max(top, y - 25)), animated: false) }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// `-demo steps`: a busy session whose newest page is a screen of steps. A step arrives
    /// every 1.5s as follow() would add it; at 12s the chat is scrolled up and back down as
    /// your finger would. Every frame's offset, height and loading state go to layout.log
    /// ("steps" lines): the chat must hold still at its end throughout.
    private func demoSteps() async {
        let start = Date()
        var next = 1.5, n = 400, last = ""
        while Date().timeIntervalSince(start) < 26 {
            let t = Date().timeIntervalSince(start)
            if t >= next {
                append([Message(id: "t\(n)", role: "tool", text: "Bash: Run step \(n)")])
                n += 1; next += 1.5
            }
            if t >= 12 && t < 12.02 { userScrolling = true; atBottom = false; flinger?.setContentOffset(CGPoint(x: 0, y: max(0, (flinger?.contentOffset.y ?? 0) - 300)), animated: true) }
            if t >= 13 && t < 13.02 { flinger.map { $0.setContentOffset(CGPoint(x: 0, y: $0.contentSize.height + $0.adjustedContentInset.bottom - $0.bounds.height), animated: true) } }
            if t >= 13.6 && t < 13.62 { userScrolling = false }
            if let s = flinger {
                let y = s.layer.presentation()?.bounds.origin.y ?? s.contentOffset.y
                let line = "y \(Int(y)) h \(Int(s.contentSize.height)) msgs \(messages.count) pos \(positioned) bottom \(atBottom) top \(nearTop) loading \(loadingOlder) first \(topMessage ?? "-")"
                if line != last {
                    layoutLog.notice("steps t \(t, format: .fixed(precision: 3), privacy: .public) \(line, privacy: .public)")
                    last = line
                }
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private func demoSlow() async {
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        let text = "Run it again, **twice**"
        await wait(1.5)
        store.drafts[agentID] = text
        await wait(1)
        store.drafts[agentID] = nil
        layoutLog.notice("motion mark send")
        send(text)
        await wait(3)
        layoutLog.notice("motion mark landed")
        append([Message(id: "d1", role: "user", text: text)])
        await wait(3)
        layoutLog.notice("motion mark busy")
        store.demoBusy(true)
        await wait(3)
        layoutLog.notice("motion mark step")
        append([Message(id: "d2", role: "tool", text: "Bash: Run the test twice")])
        await wait(3)
        layoutLog.notice("motion mark idle")
        store.demoBusy(false, last: "d4") // the turn ends before its reply streams in
        await wait(1)
        layoutLog.notice("motion mark reply")
        append([Message(id: "d4", role: "assistant", text: "Both runs passed. The race is gone.")])
        // Scrolled a little way up, a reply still brings you to the very end
        await wait(4)
        if let s = flinger { s.setContentOffset(CGPoint(x: 0, y: s.contentOffset.y - 100), animated: false) }
        await wait(1)
        layoutLog.notice("motion mark near")
        append([Message(id: "d5", role: "assistant", text: "Also tidied the test helper.")])
    }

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
        store.demoBusy(false, last: "d4") // the turn ends before its reply streams in
        await wait(0.5)
        append([Message(id: "d3b", role: "user", text: queued),
                Message(id: "d4", role: "assistant", text: "Both runs passed. The race is gone.")])
        await wait(1.5)
        jump(to: rows.first?.id ?? "end")
        await wait(1)
        append([Message(id: "d5", role: "assistant", text: "Also tidied the test helper.")])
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

/// Hands over the UIScrollView a SwiftUI ScrollView is drawn with, found from inside its content.
/// Rows built above what you're reading make the chat taller above it: the offset moves by as
/// much, in the same layout pass (the content size's own change, before anything is drawn),
/// so nothing on screen moves. SwiftUI's own anchors can't: the top anchor keeps the offset
/// and everything slid down by the new rows' height. Armed briefly for each build, only with the chat at rest.
@MainActor final class PrependHold {
    private(set) var armed = false
    private var watch: NSKeyValueObservation?
    private var until = Date.distantPast

    func attach(_ scroll: UIScrollView) {
        watch = scroll.observe(\.contentSize, options: [.old, .new]) { [weak self] s, change in
            MainActor.assumeIsolated {
                guard let self, self.armed, let old = change.oldValue, let new = change.newValue, new.height > old.height else { return }
                s.contentOffset.y += new.height - old.height
            }
        }
    }

    func arm() {
        armed = true
        until = Date().addingTimeInterval(0.4)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.4))
            if Date() >= self.until { self.armed = false }
        }
    }
}

struct EnclosingScrollView: UIViewRepresentable {
    let found: (UIScrollView) -> Void
    func makeUIView(context: Context) -> Probe { Probe(found: found) }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        let found: (UIScrollView) -> Void
        init(found: @escaping (UIScrollView) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { nil }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var view = superview
            while let v = view, !(v is UIScrollView) { view = v.superview }
            if let scroll = view as? UIScrollView { DispatchQueue.main.async { self.found(scroll) } }
        }
    }
}

/// The chat's model switching: every model to pick from, and why a switch failed.
private struct ModelSwitching: ViewModifier {
    @Binding var choosing: Bool
    @Binding var error: String?
    let current: String
    /// The model the list's "Similar" section is like
    let similarTo: String?
    let pick: (String) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $choosing) {
                ModelsView(pick: Binding(get: { current }, set: pick), similarTo: similarTo)
            }
            .alert("Couldn't change the model", isPresented: shown) {
            } message: {
                Text(error ?? "")
            }
    }

    private var shown: Binding<Bool> {
        Binding(get: { error != nil }, set: { if !$0 { error = nil } })
    }
}

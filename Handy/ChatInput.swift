import SwiftUI

/// The floating input: the current task latched on top, then the reply box. Its own view,
/// so typing only redraws the input, never the chat.
struct ChatInput: View {
    @Environment(Store.self) private var store
    let agentID: String
    let agent: Agent?
    /// What's running now, shown in the strip until it's done.
    let steps: [Message]
    let queue: [Queued]
    /// What Claude's last message asks, while it waits for your answer (its choices are in the chat)
    let asks: Asks?
    /// Your picks there: question -> chosen options
    @Binding var picks: [Int: Set<Int>]
    /// And what you typed under the questions that have no choices. A binding, like the draft
    /// and picks, so ⌘↩ (whose action can be a few keystrokes old) reads it as it is now
    @Binding var answers: [Int: String]
    /// Takes the chat to a question's choices
    let showAsk: (Int) -> Void
    /// A reply just went to an idle session: show the strip before agentd says it's working
    let starting: Bool
    /// The chat's visible height above the input: the open queue fits in it, scrolling beyond
    let room: CGFloat
    let host: Host
    let link: Reach
    /// A plan's limit stopped it and hasn't reset: nothing can be sent but Retry or another model
    var locked = false
    /// Other plans' models it can go on with now, best first (when it's blocked)
    var alternatives: [Catalog.Entry] = []
    /// The model that was refused, which they're compared with
    var refused: Catalog.Entry? = nil
    /// Switches to a model and continues; Retry (or Continue, once reset); auto-resume on or off
    var continueOn: (String) -> Void = { _ in }
    var retry: () -> Void = {}
    var autoResume: (Bool) -> Void = { _ in }
    var allModels: () -> Void = {}
    /// Closed: the model your reply resumes it on, chosen as when starting a session
    var resumeModel: Binding<String>? = nil
    let error: String?
    @Binding var collapsed: Bool
    @Binding var typing: Bool
    @Binding var stripOpen: Bool
    @Binding var queueOpen: Bool
    let send: (String) -> Void
    let stop: () -> Void
    let cancel: (Queued) -> Void
    let permit: (Choice) -> Void
    @State private var queueHeight: CGFloat = 0
    /// A reply you just queued, warping from the reply box into the clock.
    @State private var flying: Flight?
    @Namespace private var flight

    struct Flight: Equatable {
        let id = UUID()
        let text: String
        var landed = false
    }

    private var canSend: Bool { link == .online && !locked }
    /// You've picked or typed an answer in the chat
    private var answering: Bool { !picks.isEmpty || !answers.isEmpty }
    private var draft: Binding<String> {
        Binding(get: { store.drafts[agentID] ?? "" },
                set: { store.drafts[agentID] = $0.isEmpty ? nil : $0 })
    }
    private var photos: Binding<[Photo]> {
        Binding(get: { store.photos[agentID] ?? [] },
                set: { store.photos[agentID] = $0.isEmpty ? nil : $0 })
    }
    private var placeholder: String {
        if agent == nil { return "Reply to resume" }
        if locked, let b = agent?.blocked {
            return b.resets.map { "Paused until \($0.formatted(date: .omitted, time: .shortened))" } ?? "Paused: switch model or retry"
        }
        return agent?.busy == true ? "Queue a reply" : "Reply"
    }

    var body: some View {
        GlassEffectContainer(spacing: gutter) {
            VStack(spacing: gutter) {
                // The current task, with the queue beside it (above the send button)
                if let agent, agent.busy || starting || agent.inBackground || agent.todos?.contains(where: { $0.status != "completed" }) == true {
                    HStack(spacing: gutter) {
                        ActivityStrip(agent: agent, steps: steps, starting: starting, open: $stripOpen, canStop: canSend, stop: stop,
                                      choices: canSend ? agent.permit ?? [] : [], permit: permit)
                        if !queue.isEmpty { queueButton }
                    }
                    .overlay(alignment: .topTrailing) { openQueue }
                    .transition(.opacity.combined(with: .scale(0.97, anchor: .bottom)))
                } else if !queue.isEmpty {
                    HStack { Spacer(); queueButton }
                        .overlay(alignment: .topTrailing) { openQueue }
                }
                // A plan's limit stopped it: until when, and how to go on now
                if let agent, let blocked = agent.blocked, !agent.busy, !starting {
                    BlockedStrip(blocked: blocked, locked: locked, online: link == .online, alternatives: alternatives, refused: refused,
                                 continueOn: continueOn, retry: retry, autoResume: autoResume, allModels: allModels)
                        .transition(.opacity.combined(with: .scale(0.97, anchor: .bottom)))
                }
                // Claude's last message waits on your answers: what's left, and the way to it
                // (it stays when the input is put away: scrolling to a question does that)
                if let asks, !asks.required.isEmpty {
                    AskStrip(asks: asks, picks: picks, answers: answers, show: showAsk)
                        .transition(.opacity.combined(with: .scale(0.97, anchor: .bottom)))
                }
                // The machine's state lives in the header only; here, sending just locks
                if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if agent == nil, let resumeModel {
                    ModelPill(model: resumeModel, host: host)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                }
                replyRow
            }
            .edgeMargin()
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
        // An answer needs Send: the input comes back if scrolling to the question put it away
        .onChange(of: answering) { if answering && collapsed { collapsed = false } }
        .animation(motion, value: agent?.busy)
        .animation(motion, value: agent?.inBackground)
        .animation(motion, value: agent?.blocked)
        .animation(motion, value: locked)
        .animation(motion, value: starting)
        .animation(motion, value: agent?.permit)
        .animation(motion, value: asks?.required.isEmpty)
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

    /// Your picks first, then whatever you typed, then the photos' paths: the reply as it
    /// stands right now.
    private var reply: String {
        let typed = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let picked = asks?.reply(picks, answers) ?? ""
        return [picked, typed, photos.wrappedValue.paths].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private var replyRow: some View {
        let picked = asks?.reply(picks, answers) ?? ""
        return ReplyBox(text: draft, focused: $typing, placeholder: picked.isEmpty ? placeholder : "Add a note (optional)",
                        enabled: canSend && !reply.isEmpty && photos.wrappedValue.uploaded,
                        label: agent?.busy == true ? "Queue" : "Send",
                        collapsed: collapsed,
                        expand: {
                            // In one motion with the chat above it, which gives up the room
                            withAnimation(motion) {
                                collapsed = false
                                typing = true
                            }
                        },
                        photos: photos,
                        host: host,
                        action: {
                            // Read now, not when the box last drew: ⌘↩ can run an action from
                            // a few keystrokes back, which sent half the message
                            let text = reply
                            guard !text.isEmpty, photos.wrappedValue.uploaded else { return }
                            // Everything that changes the input's height goes now, together
                            // with the new bubble: the text (and the strips and choices, in send)
                            draft.wrappedValue = ""
                            photos.wrappedValue = []
                            send(text)
                        },
                        icon: {
                            Image(systemName: canSend ? (agent?.busy == true ? "text.append" : "arrow.up") : "lock.fill")
                                .contentTransition(.symbolEffect(.replace))
                        })
            .matchedGeometryEffect(id: "box", in: flight, isSource: true)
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
                    UserBubble(text: q.text) {
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = q.text }
                        if !q.sending {
                            Button("Cancel", systemImage: "xmark.circle", role: .destructive) { cancel(q) }
                        }
                    }
                        .lineLimit(4)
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
    /// Your reply is on its way and Claude is about to start: shown as working already
    var starting = false
    @Binding var open: Bool
    let canStop: Bool
    let stop: () -> Void
    /// Claude is waiting for permission: its answers, right under what it wants to do
    var choices: [Choice] = []
    var permit: (Choice) -> Void = { _ in }

    private var busy: Bool { agent.busy || starting }
    private var todos: [Todo] { agent.todos ?? [] }
    private var waiting: Bool { agent.status == "waiting" }
    /// Turn over, waiting on its background tasks
    private var background: Bool { !busy && agent.inBackground }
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
                            } else if busy {
                                Image(systemName: "sparkle").symbolEffect(.breathe)
                            } else if background {
                                Image(systemName: "hourglass").symbolEffect(.rotate, options: .repeat(.periodic(delay: 2)))
                            } else {
                                Image(systemName: "checklist")
                            }
                        }
                        .foregroundStyle(waiting ? TaskState.attention.color : busy || background ? TaskState.active.color : TaskState.done.color)
                        .font(.body.weight(.semibold))
                        .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(waiting ? "Needs you" : busy ? "Working" : background ? "In the background" : "Todo")
                                .font(.subheadline.weight(.semibold))
                            // Always a second line while working, so the strip keeps one height
                            // from the moment you send to the last step
                            if let a = [background ? agent.background?.joined(separator: " · ") : nil, agent.activity, steps.last?.text, busy && !waiting ? "Thinking…" : nil].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                                // What it wants permission for, readable before you allow it
                                Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(waiting ? 4 : 1)
                                    .multilineTextAlignment(.leading)
                                    .contentTransition(.interpolate)
                            }
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 4) {
                            // How long the turn (or the wait on its background tasks) has been going
                            if let since = agent.since, agent.busy || background {
                                Elapsed(since: since).font(.caption.weight(.semibold))
                            }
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
                if agent.busy { // nothing to stop until it has really started
                    Button(action: stop) {
                        Image(systemName: "stop.fill").font(.caption).frame(width: 28, height: 28)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .disabled(!canStop)
                    .keyboardShortcut(".", modifiers: .command)
                    .accessibilityLabel("Stop")
                }
            }
            if waiting && !choices.isEmpty {
                PermitChips(choices: choices, permit: permit)
                    .padding(.leading, 32) // under the words, past the icon's column
                    .transition(.opacity)
            }
            if open {
                VStack(alignment: .leading, spacing: 10) {
                    if !steps.isEmpty { Timeline(items: TimelineItem.steps(steps, running: busy), column: 22, spacing: 10) }
                    if !steps.isEmpty && !todos.isEmpty { Divider() }
                    if !todos.isEmpty { Timeline(items: TimelineItem.todos(todos), column: 22, spacing: 10) }
                }
                .transition(.unfold)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        // Opening or closing, the steps are cut off at the card's edge as it grows and shrinks:
        // nothing is ever drawn outside it
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        // The whole card opens and closes it, its padding too (the buttons in it still win)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture { if expandable { withAnimation(motion) { open.toggle() } } }
        .glassEffect(waiting ? .regular.tint(.orange.opacity(0.25)).interactive() : .regular.interactive(),
                     in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(motion, value: agent.activity)
        .animation(motion, value: choices)
        .animation(motion, value: agent.background)
        .animation(motion, value: agent.done)
        .animation(motion, value: steps.count)
        .sensoryFeedback(.warning, trigger: waiting) { _, new in new }
    }
}

/// A plan's limit stopped the session: which, the time left until it resets (counting down by
/// itself), whether it then continues by itself, and the other plans' models to go on with
/// now, with what they cost. Latched onto the locked input like the task strip.
struct BlockedStrip: View {
    let blocked: Blocked
    let locked: Bool
    let online: Bool
    let alternatives: [Catalog.Entry]
    let refused: Catalog.Entry?
    let continueOn: (String) -> Void
    let retry: () -> Void
    let autoResume: (Bool) -> Void
    let allModels: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: locked ? TaskState.paused.symbol : "play.circle.fill")
                    .foregroundStyle(locked ? TaskState.paused.color : TaskState.active.color)
                    .font(.body.weight(.semibold))
                    .frame(width: 22)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 1) {
                    Text(locked ? "Paused" : "Limit reset").font(.subheadline.weight(.semibold))
                    Text(blocked.message).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if locked, let resets = blocked.resets {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(resets, style: .timer).font(.subheadline.monospacedDigit().weight(.semibold))
                            .multilineTextAlignment(.trailing)
                        Text(resets.formatted(date: resets.timeIntervalSinceNow > 86400 ? .abbreviated : .omitted, time: .shortened))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 110, alignment: .trailing)
                }
            }
            HStack(spacing: 6) {
                if locked && blocked.resetsAt != nil {
                    // Whether it goes on by itself at the reset
                    Button { autoResume(!blocked.autoResume) } label: {
                        Label("Continue at reset", systemImage: blocked.autoResume ? "checkmark.circle.fill" : "circle")
                            .chip(on: blocked.autoResume)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(blocked.autoResume ? .isSelected : [])
                } else {
                    // Reset (or nobody says when): try it now
                    Button(action: retry) {
                        Label(locked ? "Retry" : "Continue", systemImage: "arrow.clockwise").chip(on: !locked)
                    }
                    .buttonStyle(.plain)
                }
            }
            .disabled(!online)
            if !alternatives.isEmpty || locked {
                VStack(alignment: .leading, spacing: 6) {
                    Text(refused.map { "Or go on now with one like \($0.name)" } ?? "Or go on now with").font(.caption).foregroundStyle(.secondary)
                    // Wrapped, not scrolled: every chip stays inside the card
                    FlowLayout(spacing: 6) {
                        ForEach(alternatives) { m in
                            Button { continueOn(m.id) } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(m.name).font(.subheadline.weight(.medium))
                                    Text(m.note(vs: refused)).font(.caption2).foregroundStyle(.secondary)
                                }
                                .chip(on: false)
                            }
                            .buttonStyle(.plain)
                        }
                        Button(action: allModels) { Label("All models", systemImage: "chart.bar.xaxis").chip(on: false) }
                            .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(!online)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        // Nothing is ever drawn outside the card, growing or shrinking
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .glassEffect(.regular.tint(TaskState.paused.color.opacity(locked ? 0.18 : 0.06)).interactive(),
                     in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(motion, value: locked)
        .animation(motion, value: blocked.autoResume)
        .sensoryFeedback(.warning, trigger: blocked.at)
    }
}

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

struct ChatView: View {
    @Environment(Store.self) private var store
    let host: Host
    let agentID: String
    @State private var draft = ""
    @State private var outbox: [Outgoing] = []
    @State private var error: String?

    private var agent: Agent? { store.states[host.name]?.sessions.first { $0.id == agentID } }
    private var messages: [Message] { store.messages[agentID] ?? [] }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(messages) { MessageView(message: $0) }
                    ForEach(outbox) { item in
                        OutgoingView(item: item, retry: { Task { await deliver(item.id) } },
                                     remove: { Task { await remove(item) } })
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if let agent, agent.busy {
                        HStack(spacing: 6) {
                            StatusText(status: agent.status)
                            if let a = agent.activity { Text(a).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                        }
                        .transition(.opacity)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding()
                .animation(.spring(duration: 0.35), value: outbox)
                .animation(.easeOut(duration: 0.25), value: messages)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count + outbox.count) { withAnimation { proxy.scrollTo("end") } }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(agent?.name ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let agent {
                Button("Jump in", systemImage: "terminal") { store.jump(agent, on: host) }
            }
        }
        .task { await follow() }
        .onChange(of: messages) { reconcile() }
        .onChange(of: agent?.queued) { reconcile() }
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(agent?.busy == true ? "Queue a reply" : "Reply", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.roundedBorder)
                if agent?.busy == true {
                    Button {
                        Task { await stop() }
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.title2)
                    }
                    .tint(.secondary)
                    .accessibilityLabel("Stop")
                    .transition(.scale.combined(with: .opacity))
                }
                Button {
                    send()
                } label: {
                    Image(systemName: agent?.busy == true ? "text.append" : "arrow.up.circle.fill").font(.title2)
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel(agent?.busy == true ? "Queue" : "Send")
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .animation(.snappy, value: agent?.busy)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Streams this session's messages (and the machine's state) until the view goes away.
    private func follow() async {
        var backoff: Double = 0.5
        while !Task.isCancelled {
            do {
                for try await event in API(host: host).events(session: agentID) where event.name == "messages" {
                    backoff = 0.5
                    if let m = try? JSONDecoder().decode([Message].self, from: event.data), m != messages {
                        store.messages[agentID] = m
                    }
                }
            } catch {}
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 8)
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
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

struct OutgoingView: View {
    let item: Outgoing
    let retry: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 40)
                Text(item.text)
                    .padding(10)
                    .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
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

struct MessageView: View {
    let message: Message

    var body: some View {
        switch message.role {
        case "user":
            HStack {
                Spacer(minLength: 40)
                Text(message.text)
                    .padding(10)
                    .background(.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
            }
        case "tool":
            Label(message.text, systemImage: "circle.dotted")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        default:
            Text(markdown(message.text)).textSelection(.enabled)
        }
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

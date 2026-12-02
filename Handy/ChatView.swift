import SwiftUI

struct ChatView: View {
    @Environment(Store.self) private var store
    let host: Host
    let agentID: String
    @State private var messages: [Message] = []
    @State private var draft = ""
    @State private var error: String?
    @State private var sending = false

    private var agent: Agent? { store.states[host.id]?.sessions.first { $0.id == agentID } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(messages.enumerated()), id: \.offset) { _, m in
                        MessageView(message: m)
                    }
                    if let agent, agent.status != "idle" {
                        HStack(spacing: 6) {
                            StatusText(status: agent.status)
                            if let a = agent.activity { Text(a).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding()
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: messages.count) { withAnimation { proxy.scrollTo("end") } }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(agent?.name ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let agent {
                Button("Jump in", systemImage: "terminal") { store.jump(agent, on: host) }
            }
        }
        .task {
            while !Task.isCancelled {
                if let m = try? await API(host: host).messages(agentID), m != messages { messages = m }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack(alignment: .bottom) {
                TextField("Reply", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.roundedBorder)
                Button {
                    Task { await send() }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func send() async {
        sending = true
        defer { sending = false }
        do {
            try await API(host: host).send(agentID, draft)
            draft = ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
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

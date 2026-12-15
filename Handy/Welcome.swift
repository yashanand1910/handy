import SwiftUI

/// First launch, until a machine is paired: how to set up agentd and pair it, or the demo.
struct WelcomeView: View {
    @Environment(Store.self) private var store
    @State private var manual = false
    @State private var subscribe = false

    private let install = "curl -fsSL https://handy.yashanand.dev/install | sh"
    private let setup = "agentd setup https://<your machine>"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 12) {
                        Image("Logo").resizable().frame(width: 96, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        Text("Handy").font(.largeTitle.weight(.bold))
                        Text("Your coding agents, in your pocket. Watch your Claude Code sessions, answer them, and start new ones on any of your machines.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section("On your computer") {
                    Step(n: 1) { Command(text: install, caption: "Install agentd, which runs your sessions (Linux, with Claude Code)") }
                    Step(n: 2) { Text("Make it reachable from your phone: Tailscale, or a Cloudflare tunnel") }
                    Step(n: 3) { Command(text: setup, caption: "Starts agentd and prints a code to pair this app") }
                    Step(n: 4) { Text("Scan the code with your iPhone's Camera") }
                    Link(destination: URL(string: "https://handy.yashanand.dev/docs/")!) {
                        Label("Setup guide", systemImage: "book")
                    }
                }
                Section {
                    Button("Enter URL and token", systemImage: "keyboard") { manual = true }
                    Button("Try the demo", systemImage: "play.rectangle") { store.startDemo() }
                    Button("Start your free week", systemImage: "sparkles") { subscribe = true }
                }
            }
            .sheet(isPresented: $manual) { PairView() }
            .sheet(isPresented: $subscribe) { PaywallView() }
        }
    }
}

/// A command to copy, with what it does.
private struct Command: View {
    let text: String
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(text).font(.footnote.monospaced()).textSelection(.enabled)
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                    .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.small)
            }
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Pairs a machine by hand: where agentd answers, and its token (~/.config/agentd/token).
struct PairView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var url = "https://"
    @State private var token = ""
    @State private var checking = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://my-machine.example.ts.net", text: $url)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Token", text: $token)
                } footer: {
                    Text("The token is in ~/.config/agentd/token on the machine. It only ever goes to the machines you pair.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Pair a machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pair", systemImage: "checkmark") { Task { await check() } }
                        .disabled(checking || !url.hasPrefix("https://") || token.isEmpty)
                }
            }
        }
    }

    /// Pairs only a machine that answers with this token
    private func check() async {
        checking = true
        defer { checking = false }
        let base = url.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        Config.pair(url: base, token: token)
        do {
            _ = try await API(url: base).machines(fresh: true)
            store.pair(url: base, token: token)
            dismiss()
        } catch {
            Config.unpair(url: base)
            withAnimation(motion) { self.error = "Couldn't reach agentd there: \(error.localizedDescription)" }
        }
    }
}

/// Over the demo started from Welcome: the way out, to pair a real machine.
struct DemoBar: View {
    @Environment(Store.self) private var store

    var body: some View {
        HStack {
            Text("Demo").font(.subheadline.weight(.semibold))
            Text("Sample sessions").font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Button("Pair a machine") { store.leaveDemo() }.buttonStyle(.glassProminent).controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassEffect(.regular, in: Capsule())
        .padding(.horizontal)
    }
}

import AuthenticationServices
import Network
import SwiftUI

/// Settings' ChatGPT section: your machines run OpenAI's models on your ChatGPT plan once
/// signed in (OpenAI's Sign in with ChatGPT for self-hosted apps). One sign-in signs in every
/// online machine: you approve Handy once, and the rest reuse that approval.
struct ChatGPTSection: View {
    @Environment(Store.self) private var store
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var status: [String: ChatGPTStatus] = [:]
    @State private var unavailable: Set<String> = []
    @State private var busy: Set<String> = []
    @State private var error: String?

    /// Online machines not signed in yet
    private var waiting: [Host] { store.hosts.filter { $0.online && status[$0.name]?.signedIn == false } }
    /// A signed-in machine's registration, which the others sign in with
    private var registration: ChatGPTStatus? { status.values.first { $0.signedIn && $0.clientID != nil } }

    var body: some View {
        Section {
            ForEach(store.hosts) { host in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.name)
                        Text(line(host)).font(.caption).foregroundStyle(.secondary)
                            .contentTransition(.interpolate)
                    }
                    Spacer()
                    if busy.contains(host.name) {
                        ProgressView()
                    } else if status[host.name]?.signedIn == true, host.online {
                        Button("Sign out") { Task { await signOut(host) } }
                            .buttonStyle(.borderless).tint(.red)
                    }
                }
                .animation(motion, value: status[host.name])
            }
            if !waiting.isEmpty && busy.isEmpty {
                Button {
                    Task { await signIn(waiting) }
                } label: {
                    Text(registration == nil ? "Sign in to ChatGPT"
                         : waiting.count == 1 ? "Sign in \(waiting[0].name)" : "Sign in \(waiting.count) more machines")
                }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("ChatGPT plan")
        } footer: {
            Text("Signed-in machines run OpenAI's models on your ChatGPT plan instead of OpenRouter credit. You approve Handy once; every machine then signs in with that approval.")
        }
        .task { await load() }
    }

    private func line(_ host: Host) -> String {
        if Demo.screen != nil { return "Demo" }
        guard host.online else { return "Offline" }
        guard let s = status[host.name] else { return unavailable.contains(host.name) ? "Unavailable" : "Checking…" }
        guard s.signedIn else { return "Not signed in" }
        return [s.email, "\(s.models.count) models"].compactMap { $0 }.joined(separator: " · ")
    }

    private func load() async {
        guard Demo.screen == nil else { return }
        await withTaskGroup(of: (String, ChatGPTStatus?).self) { group in
            for host in store.hosts where host.online {
                group.addTask { (host.name, try? await API(host: host).chatgpt()) }
            }
            for await (name, s) in group {
                if let s { status[name] = s } else { unavailable.insert(name) }
            }
        }
    }

    /// Signs the machines in, one after another in a single ChatGPT sheet. ChatGPT sends the
    /// browser back to 127.0.0.1:1455, which is this phone: Handy listens there meanwhile,
    /// hands each answer to its machine (which holds the rest of its sign-in), and sends the
    /// browser on to the next machine's sign-in, which reuses the registration you approved.
    private func signIn(_ targets: [Host]) async {
        guard !targets.isEmpty else { return }
        busy = Set(targets.map(\.name))
        error = nil
        defer { busy = [] }
        let chain = SignInChain(targets: targets, registration: registration)
        chain.done = { name, s in status[name] = s; busy.remove(name) }
        chain.failed = { name, e in error = "\(name): \(e.localizedDescription)"; busy.remove(name) }
        let catcher = LoopbackCatcher()
        do {
            guard let url = try await chain.first() else { return }
            catcher.handler = { await chain.next(after: $0) }
            try catcher.start()
            defer { catcher.stop() }
            _ = try await webAuth.authenticate(using: url, callback: .customScheme(LoopbackCatcher.scheme),
                                               preferredBrowserSession: .shared, additionalHeaderFields: [:])
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            // You closed it
        } catch {
            self.error = error.localizedDescription
        }
        await store.loadCatalog(force: true)
    }

    private func signOut(_ host: Host) async {
        busy = [host.name]
        defer { busy = [] }
        do {
            status[host.name] = try await API(host: host).chatgptLogout()
            await store.loadCatalog(force: true)
        } catch {
            self.error = "\(host.name): \(error.localizedDescription)"
        }
    }
}

/// The machines of one sign-in, in turn: the first one's ChatGPT page, then for each answer
/// that comes back, the next machine's page (nil when they're all done).
@MainActor
final class SignInChain {
    private var queue: [Host]
    private var current: Host?
    private var registration: ChatGPTStatus?
    var done: (String, ChatGPTStatus) -> Void = { _, _ in }
    var failed: (String, Error) -> Void = { _, _ in }

    init(targets: [Host], registration: ChatGPTStatus?) {
        queue = targets
        self.registration = registration
    }

    func first() async throws -> URL? {
        let host = queue.removeFirst()
        current = host
        return try await API(host: host).chatgptLogin(registration)
    }

    func next(after back: URL) async -> URL? {
        if let host = current {
            do {
                let s = try await API(host: host).chatgptCallback(back)
                done(host.name, s)
                if registration == nil, s.clientID != nil { registration = s }
            } catch {
                failed(host.name, error)
                if registration == nil { return nil } // without a registration, the rest would each ask you
            }
        }
        current = nil
        while !queue.isEmpty {
            let host = queue.removeFirst()
            do {
                let u = try await API(host: host).chatgptLogin(registration)
                current = host
                return u
            } catch {
                failed(host.name, error)
            }
        }
        return nil
    }
}

/// A small web server on 127.0.0.1:1455, where ChatGPT's sign-in sends the browser back.
/// Each answer goes to the handler, and the browser on to the URL it returns; with none,
/// to handy-signin://done, which ends the sign-in sheet.
final class LoopbackCatcher: @unchecked Sendable {
    static let scheme = "handy-signin"
    private var listener: NWListener?
    var handler: @MainActor (URL) async -> URL? = { _ in nil }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: 1455)
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { data, _, _, _ in
                let line = data.flatMap { String(data: $0, encoding: .utf8) }?.components(separatedBy: "\r\n").first ?? ""
                let parts = line.split(separator: " ")
                func reply(_ head: String) {
                    conn.send(content: Data((head + "Content-Length: 0\r\nConnection: close\r\n\r\n").utf8),
                              completion: .contentProcessed { _ in conn.cancel() })
                }
                guard parts.count >= 2, parts[1].hasPrefix("/auth/callback"), let back = URL(string: "http://127.0.0.1:1455" + parts[1]),
                      let handler = self?.handler else {
                    reply("HTTP/1.1 404 Not Found\r\n")
                    return
                }
                Task { @MainActor in
                    let next = await handler(back)
                    reply("HTTP/1.1 302 Found\r\nLocation: \(next?.absoluteString ?? Self.scheme + "://done")\r\n")
                }
            }
        }
        l.start(queue: .main)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

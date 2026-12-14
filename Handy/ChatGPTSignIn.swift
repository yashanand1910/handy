import AuthenticationServices
import Network
import SwiftUI

/// Settings' ChatGPT section: each machine signs in to your ChatGPT plan on its own (OpenAI's
/// Sign in with ChatGPT for self-hosted apps), and then runs OpenAI's models on it.
struct ChatGPTSection: View {
    @Environment(Store.self) private var store
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var status: [String: ChatGPTStatus] = [:]
    @State private var busy: String?
    @State private var error: String?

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
                    if busy == host.name {
                        ProgressView()
                    } else if let s = status[host.name], host.online {
                        Button(s.signedIn ? "Sign out" : "Sign in") {
                            Task { if s.signedIn { await signOut(host) } else { await signIn(host) } }
                        }
                        .buttonStyle(.borderless)
                        .tint(s.signedIn ? .red : .accentColor)
                    }
                }
                .animation(motion, value: status[host.name])
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("ChatGPT plan")
        } footer: {
            Text("A signed-in machine runs OpenAI's models on your ChatGPT plan instead of OpenRouter credit. Each machine signs in on its own.")
        }
        .task { await load() }
    }

    private func line(_ host: Host) -> String {
        guard host.online else { return "Offline" }
        guard let s = status[host.name] else { return "Checking…" }
        guard s.signedIn else { return "Not signed in" }
        return [s.email, "\(s.models.count) models"].compactMap { $0 }.joined(separator: " · ")
    }

    private func load() async {
        for host in store.hosts where host.online {
            if let s = try? await API(host: host).chatgpt() { status[host.name] = s }
        }
    }

    /// Opens ChatGPT's sign-in. It sends the browser back to 127.0.0.1:1455, which is this
    /// phone: Handy listens there meanwhile, hands what came back to the machine (which holds
    /// the rest of the sign-in), and sends the browser on to close itself.
    private func signIn(_ host: Host) async {
        busy = host.name
        error = nil
        defer { busy = nil }
        let catcher = LoopbackCatcher()
        do {
            let url = try await API(host: host).chatgptLogin()
            try catcher.start()
            defer { catcher.stop() }
            _ = try await webAuth.authenticate(using: url, callback: .customScheme(LoopbackCatcher.scheme),
                                               preferredBrowserSession: .shared, additionalHeaderFields: [:])
            guard let back = catcher.received else {
                throw APIError(errorDescription: "ChatGPT didn't send the sign-in back to Handy")
            }
            status[host.name] = try await API(host: host).chatgptCallback(back)
            await store.loadCatalog(force: true)
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            // You closed it
        } catch {
            self.error = "\(host.name): \(error.localizedDescription)"
        }
    }

    private func signOut(_ host: Host) async {
        busy = host.name
        defer { busy = nil }
        do {
            status[host.name] = try await API(host: host).chatgptLogout()
            await store.loadCatalog(force: true)
        } catch {
            self.error = "\(host.name): \(error.localizedDescription)"
        }
    }
}

/// A one-request web server on 127.0.0.1:1455, where ChatGPT's sign-in sends the browser back.
/// It keeps that URL and redirects the browser to handy-signin://done, which ends the sign-in
/// sheet.
final class LoopbackCatcher: @unchecked Sendable {
    static let scheme = "handy-signin"
    private var listener: NWListener?
    private(set) var received: URL?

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
                var reply = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                if parts.count >= 2, parts[1].hasPrefix("/auth/callback"), let u = URL(string: "http://127.0.0.1:1455" + parts[1]) {
                    self?.received = u
                    reply = "HTTP/1.1 302 Found\r\nLocation: \(Self.scheme)://done\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                }
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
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

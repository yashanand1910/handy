import Foundation
import Network
import Observation
import SwiftUI

/// How the app can reach a machine right now. Sending needs .online.
enum Reach: Equatable {
    case online, connecting, unreachable, offline, noInternet

    var label: String {
        switch self {
        case .online: "online"
        case .connecting: "connecting"
        case .unreachable: "not responding"
        case .offline: "offline"
        case .noInternet: "no internet"
        }
    }

    var color: Color {
        switch self {
        case .online: .green
        case .connecting: .orange
        case .unreachable, .noInternet: .red
        case .offline: .gray
        }
    }
}

/// Every machine and its sessions, kept live over each machine's /events stream while the
/// app is in front. The last known state is saved, so the app opens instantly with it.
@MainActor @Observable
final class Store {
    private(set) var hosts: [Host]
    private(set) var states: [String: HostState]
    /// Each opened chat's messages, so reopening one shows them at once.
    var messages: [String: [Message]] = [:]
    /// The newest message you've seen in each session, for unread dots and where a chat opens.
    private(set) var seen: [String: String]

    private var connected: Set<String> = []
    /// Machines whose stream has been down longer than the grace period.
    private var stale: Set<String> = []
    private var internet = true
    private var lastEvent: [String: Date] = [:]
    private var streams: [String: Task<Void, Never>] = [:]
    private var loops: [Task<Void, Never>] = []
    private let monitor = NWPathMonitor()
    private static let grace: TimeInterval = 15

    init() {
        hosts = Self.load("machines") ?? []
        states = Self.load("states") ?? [:]
        seen = Self.load("seen") ?? [:]
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.internet = up }
        }
        monitor.start(queue: .main)
    }

    func link(_ host: Host) -> Reach {
        if !internet { return .noInternet }
        if !host.online { return .offline }
        if connected.contains(host.name) { return .online }
        return stale.contains(host.name) ? .unreachable : .connecting
    }

    func unread(_ agent: Agent) -> Bool {
        guard let last = agent.last, let s = seen[agent.id] else { return false }
        return last != s
    }

    func markSeen(_ agentID: String, _ messageID: String) {
        guard seen[agentID] != messageID else { return }
        seen[agentID] = messageID
        Self.save("seen", seen)
    }

    /// The app came to the front: find machines, connect, and watch for silence.
    func activate() {
        deactivate()
        let now = Date()
        for host in hosts { lastEvent[host.name] = now }
        loops = [
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.discover()
                    try? await Task.sleep(for: .seconds(60))
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    self?.checkStale()
                }
            },
        ]
        connect()
    }

    /// The app left the front: drop the streams quietly (iOS would cut them anyway) and save.
    func deactivate() {
        loops.forEach { $0.cancel() }
        streams.values.forEach { $0.cancel() }
        loops = []
        streams = [:]
        connected = []
        stale = []
        Self.save("states", states)
    }

    /// Asks the machines we know, then the built-in seeds, for the full list.
    func discover() async {
        var urls = hosts.map(\.url)
        for seed in Config.seeds where !urls.contains(seed) { urls.append(seed) }
        for url in urls {
            if let list = try? await API(url: url).machines(), !list.isEmpty {
                if list != hosts {
                    hosts = list.sorted { $0.name < $1.name }
                    Self.save("machines", hosts)
                }
                connect()
                return
            }
        }
    }

    /// One-off fetch, for pull to refresh and right after starting a session.
    func refresh() async {
        await discover()
        for host in hosts where host.online {
            if let s = try? await API(host: host).state() { update(host.name, s) }
        }
    }

    private func connect() {
        for host in hosts where host.online && streams[host.name] == nil {
            lastEvent[host.name] = lastEvent[host.name] ?? Date()
            streams[host.name] = Task { [weak self] in await self?.stream(host) }
        }
        for (name, task) in streams where !hosts.contains(where: { $0.name == name && $0.online }) {
            task.cancel()
            streams[name] = nil
            connected.remove(name)
        }
    }

    private func stream(_ host: Host) async {
        var backoff: Double = 0.5
        while !Task.isCancelled {
            do {
                for try await event in API(host: host).events() {
                    backoff = 0.5
                    lastEvent[host.name] = Date()
                    connected.insert(host.name)
                    stale.remove(host.name)
                    if event.name == "state", let s = try? JSONDecoder().decode(HostState.self, from: event.data) {
                        update(host.name, s)
                    }
                }
            } catch {}
            if connected.remove(host.name) != nil { lastEvent[host.name] = Date() } // grace runs from the drop
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 8)
        }
    }

    private func update(_ name: String, _ s: HostState) {
        lastEvent[name] = Date()
        // A session we haven't seen before starts read: only what arrives later is new.
        var first = false
        for a in s.sessions where seen[a.id] == nil {
            if let last = a.last { seen[a.id] = last; first = true }
        }
        if first { Self.save("seen", seen) }
        if states[name] != s { states[name] = s }
    }

    private func checkStale() {
        let now = Date()
        var next: Set<String> = []
        for host in hosts where host.online && !connected.contains(host.name) {
            if now.timeIntervalSince(lastEvent[host.name] ?? now) > Self.grace { next.insert(host.name) }
        }
        if next != stale { stale = next }
    }

    /// Fills the store with Demo data instead of connecting (CI screenshots).
    func loadDemo(busy: Bool) {
        hosts = [Demo.host]
        states = ["dev1": Demo.state(busy: busy)]
        messages = ["s1": Demo.messages]
        seen = ["s1": "m6", "s2": "x1"]
        connected = ["dev1"]
    }

    /// Lands in the agent's tmux pane via the "Handy <host>" Shortcut, which opens the host's
    /// Rootshell profile with the Shortcut input as its command.
    func jump(_ agent: Agent, on host: Host) {
        guard let attach = agent.attach else { return }
        var c = URLComponents(string: "shortcuts://run-shortcut")!
        c.queryItems = [
            .init(name: "name", value: "Handy \(host.name)"),
            .init(name: "input", value: "text"),
            .init(name: "text", value: attach),
        ]
        if let url = c.url { UIApplication.shared.open(url) }
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func save<T: Encodable>(_ key: String, _ value: T) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }
}

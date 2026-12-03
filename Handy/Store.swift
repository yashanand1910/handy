import Foundation
import Observation
import UIKit

/// Every machine and its sessions, kept live over each machine's /events stream while the
/// app is in front. The last known state is saved, so the app opens instantly with it.
@MainActor @Observable
final class Store {
    private(set) var hosts: [Host]
    private(set) var states: [String: HostState]
    /// Machines whose stream has been silent too long. Only these show as offline: a dropped
    /// connection that comes back within the grace period never shows at all.
    private(set) var stale: Set<String> = []
    /// Each opened chat's messages, so reopening one shows them at once.
    var messages: [String: [Message]] = [:]

    private var lastEvent: [String: Date] = [:]
    private var streams: [String: Task<Void, Never>] = [:]
    private var loops: [Task<Void, Never>] = []
    private static let grace: TimeInterval = 15

    init() {
        hosts = Self.load("machines") ?? []
        states = Self.load("states") ?? [:]
    }

    func offline(_ host: Host) -> Bool { !host.online || stale.contains(host.name) }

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
                    try? await Task.sleep(for: .seconds(3))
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
        }
    }

    private func stream(_ host: Host) async {
        var backoff: Double = 0.5
        while !Task.isCancelled {
            do {
                for try await event in API(host: host).events() {
                    backoff = 0.5
                    lastEvent[host.name] = Date()
                    stale.remove(host.name)
                    if event.name == "state", let s = try? JSONDecoder().decode(HostState.self, from: event.data) {
                        update(host.name, s)
                    }
                }
            } catch {}
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 8)
        }
    }

    private func update(_ name: String, _ s: HostState) {
        lastEvent[name] = Date()
        if states[name] != s { states[name] = s }
    }

    private func checkStale() {
        let now = Date()
        var next: Set<String> = []
        for host in hosts where host.online {
            if now.timeIntervalSince(lastEvent[host.name] ?? now) > Self.grace { next.insert(host.name) }
        }
        if next != stale { stale = next }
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

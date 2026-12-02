import Foundation
import Observation
import UIKit

@Observable
final class Store {
    var hosts: [Host] { didSet { save() } }
    var states: [UUID: HostState] = [:]
    var errors: [UUID: String] = [:]

    init() {
        let data = UserDefaults.standard.data(forKey: "hosts") ?? Data()
        hosts = (try? JSONDecoder().decode([Host].self, from: data)) ?? []
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(hosts), forKey: "hosts")
    }

    func refresh() async {
        for host in hosts {
            do {
                states[host.id] = try await API(host: host).state()
                errors[host.id] = nil
            } catch {
                errors[host.id] = error.localizedDescription
            }
        }
    }

    /// Lands in the agent's tmux pane via the "Handy <host>" Shortcut, which opens the host's
    /// Rootshell profile with the Shortcut input as its command.
    @MainActor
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
}

import ActivityKit
import Foundation

/// Hands agentd the tokens it needs to drive the Live Activity: the app-wide push-to-start
/// token (to every machine) and each running activity's update token (to its own machine).
/// Runs until cancelled; the store restarts it when the machines that are online change.
enum LiveActivity {
    static func register(_ hosts: [Host]) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await data in Activity<AgentsAttributes>.pushToStartTokenUpdates {
                    for host in hosts {
                        try? await API(host: host).registerPush(kind: "start", token: data.hex, label: host.name)
                    }
                }
            }
            group.addTask { await reportGone(hosts) }
            for activity in Activity<AgentsAttributes>.activities {
                group.addTask { await watch(activity, hosts) }
            }
            // Spawns and terminations: their tokens go to the machine running them
            for activity in Activity<MachineAttributes>.activities {
                group.addTask { await watchOp(activity, hosts) }
            }
            // New activities, including ones agentd starts by push while the app is in the background.
            group.addTask {
                await withTaskGroup(of: Void.self) { inner in
                    for await activity in Activity<AgentsAttributes>.activityUpdates {
                        inner.addTask { await watch(activity, hosts) }
                    }
                }
            }
        }
    }

    /// A machine whose activity is gone (dismissed, or ended by iOS) starts a new one on its
    /// next change, instead of updating one nobody can see. Runs whenever the app comes to the
    /// front: a card dismissed while the app wasn't running never reports itself. A dismissed
    /// card can still be listed, so only active (or stale) ones count as showing.
    static func reportGone(_ hosts: [Host]) async {
        let showing = Set(Activity<AgentsAttributes>.activities
            .filter { $0.activityState == .active || $0.activityState == .stale }
            .map(\.attributes.host))
        for host in hosts where !showing.contains(host.name) {
            try? await API(host: host).registerPush(kind: "ended", token: "-", label: host.name)
        }
    }

    /// Starts the Live Activity of a spawn or termination that `host` just took on, and hands
    /// it the activity's update token.
    @MainActor static func start(op id: String, kind: String, name: String, on host: Host) {
        let attributes = MachineAttributes(id: id, kind: kind, name: name, driver: host.name)
        let state = MachineAttributes.ContentState(status: "running", steps: [["spawn": "Launch", "terminate": "Nuke", "update": "Pull", "image": "Commit"][kind] ?? "Start"], step: 0,
                                                   detail: "", started: Int(Date().timeIntervalSince1970), error: "")
        guard let activity = try? Activity.request(attributes: attributes, content: .init(state: state, staleDate: nil), pushType: .token) else { return }
        Task { await watchOp(activity, [host]) }
    }

    private static func watchOp(_ activity: Activity<MachineAttributes>, _ hosts: [Host]) async {
        guard let host = hosts.first(where: { $0.name == activity.attributes.driver }) else { return }
        for await data in activity.pushTokenUpdates {
            try? await API(host: host).registerPush(kind: "op", token: data.hex, label: activity.attributes.id)
        }
    }

    private static func watch(_ activity: Activity<AgentsAttributes>, _ hosts: [Host]) async {
        guard let host = hosts.first(where: { $0.name == activity.attributes.host }) else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await data in activity.pushTokenUpdates {
                    try? await API(host: host).registerPush(kind: "update", token: data.hex, label: host.name)
                }
            }
            // Swiped away or ended: tell agentd, so the next change starts a new one. With its
            // token: an old activity leaving the Lock Screen mustn't drop the one agentd updates now.
            group.addTask {
                for await state in activity.activityStateUpdates where state == .dismissed || state == .ended {
                    try? await API(host: host).registerPush(kind: "ended", token: activity.pushToken?.hex ?? "-", label: host.name)
                }
            }
        }
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

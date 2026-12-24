import ActivityKit
import Foundation

/// Hands agentd the tokens it needs to drive the Live Activity: the app-wide push-to-start
/// token (to every machine) and each running activity's update token (to its own machine).
/// Runs until cancelled; the store restarts it when the machines that are online change.
enum LiveActivity {
    /// Each device has its own activity per machine: agentd tracks them apart by this id, so
    /// the iPad having no card never makes agentd start another on the phone.
    static func register(_ hosts: [Host], device: String) async {
        await endExtras()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await data in Activity<AgentsAttributes>.pushToStartTokenUpdates {
                    for host in hosts {
                        try? await API(host: host).registerPush(kind: "start", token: data.hex, label: host.name, device: device)
                    }
                }
            }
            group.addTask { await reportGone(hosts, device: device) }
            // Only cards still showing: an ended one's token mustn't replace the current one's.
            for activity in Activity<AgentsAttributes>.activities where showing(activity) {
                group.addTask { await watch(activity, hosts, device: device) }
            }
            // Spawns and terminations: their tokens go to the machine running them
            for activity in Activity<MachineAttributes>.activities {
                group.addTask { await watchOp(activity, hosts) }
            }
            // New activities, including ones agentd starts by push while the app is in the background.
            group.addTask {
                await withTaskGroup(of: Void.self) { inner in
                    for await activity in Activity<AgentsAttributes>.activityUpdates {
                        await endExtras(keeping: activity)
                        guard showing(activity) else { continue }
                        inner.addTask { await watch(activity, hosts, device: device) }
                    }
                }
            }
        }
    }

    /// A machine whose activity is gone (dismissed, or ended by iOS) starts a new one on its
    /// next change, instead of updating one nobody can see. Runs whenever the app comes to the
    /// front: a card dismissed while the app wasn't running never reports itself. A dismissed
    /// card can still be listed, so only active (or stale) ones count as showing.
    static func reportGone(_ hosts: [Host], device: String) async {
        let listed = Set(Activity<AgentsAttributes>.activities.filter(showing)
            .compactMap { $0.attributes.machine(in: hosts).map { Host.key($0.url) } })
        for host in hosts where !listed.contains(Host.key(host.url)) {
            try? await API(host: host).registerPush(kind: "ended", token: "-", label: host.name, device: device)
        }
    }

    private static func showing(_ a: Activity<AgentsAttributes>) -> Bool {
        a.activityState == .active || a.activityState == .stale
    }

    /// One card per machine: agentd updates only one, so any other is stuck and goes. The one
    /// agentd started last stays; `activityUpdates` also reports old cards, in any order. Cards
    /// from an older agentd don't say when: then the new one (`keeping`), else the last listed.
    private static func endExtras(keeping new: Activity<AgentsAttributes>? = nil) async {
        let cards = Activity<AgentsAttributes>.activities.filter(showing)
        // A machine is its address (newer agentd), else its name
        func machine(_ a: Activity<AgentsAttributes>) -> String { a.attributes.url.map(Host.key) ?? a.attributes.host }
        for host in Set(cards.map(machine)) {
            let mine = cards.filter { machine($0) == host }
            let latest = mine.compactMap(\.attributes.started).max()
            let keep = latest.flatMap { at in mine.last { $0.attributes.started == at }?.id }
                ?? new.flatMap { n in machine(n) == host ? n.id : nil } ?? mine.last?.id
            for activity in mine where activity.id != keep {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Starts the Live Activity of a spawn or termination that `host` just took on, and hands
    /// it the activity's update token.
    @MainActor static func start(op id: String, kind: String, name: String, on host: Host) {
        let attributes = MachineAttributes(id: id, kind: kind, name: name, driver: host.name)
        let state = MachineAttributes.ContentState(status: "running", steps: [["spawn": "Launch", "terminate": "Nuke", "update": "Claude Code", "image": "Push"][kind] ?? "Start"], step: 0,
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

    private static func watch(_ activity: Activity<AgentsAttributes>, _ hosts: [Host], device: String) async {
        guard let host = activity.attributes.machine(in: hosts) else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await data in activity.pushTokenUpdates {
                    try? await API(host: host).registerPush(kind: "update", token: data.hex, label: host.name, device: device)
                }
            }
            // Swiped away or ended: tell agentd, so the next change starts a new one. With its
            // token: an old activity leaving the Lock Screen mustn't drop the one agentd updates now.
            group.addTask {
                for await state in activity.activityStateUpdates where state == .dismissed || state == .ended {
                    try? await API(host: host).registerPush(kind: "ended", token: activity.pushToken?.hex ?? "-", label: host.name, device: device)
                }
            }
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

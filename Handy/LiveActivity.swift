import ActivityKit
import Foundation

/// Hands agentd the tokens it needs to drive the Live Activity: the app-wide push-to-start
/// token (to every machine) and each running activity's update token (to its own machine).
/// Runs until cancelled; AgentsView restarts it when the machine list changes.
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
            for activity in Activity<AgentsAttributes>.activities {
                group.addTask { await watch(activity, hosts) }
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

    private static func watch(_ activity: Activity<AgentsAttributes>, _ hosts: [Host]) async {
        guard let host = hosts.first(where: { $0.name == activity.attributes.host }) else { return }
        for await data in activity.pushTokenUpdates {
            try? await API(host: host).registerPush(kind: "update", token: data.hex, label: host.name)
        }
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

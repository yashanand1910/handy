import ActivityKit

/// One Live Activity per machine, started and updated by that machine's agentd over APNs.
/// Field names are the JSON keys agentd sends (agentd/apns.go Summary).
struct AgentsAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var working: Int
        var waiting: Int
        var finished: Int // finished since the app was last opened
        var title: String
        var step: String
        var done: Int
        var total: Int
    }

    var host: String
}

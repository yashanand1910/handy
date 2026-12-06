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
        var queued: Int?     // replies waiting for a turn to end, every session (newer agentd)
        var background: Int? // sessions waiting on tasks they left running (newer agentd)
        var sessions: [Line]? // the lead first, then up to three more (newer agentd)
    }

    /// One session on the activity.
    struct Line: Codable, Hashable {
        var title: String
        var status: String // working | waiting | background | done | idle
        var step: String
        var done: Int
        var total: Int
        var queued: Int
        var steps: [String]? // its latest tool steps, or the background tasks it waits on
        var since: Int? // when that status began, unix seconds, for its timer (newer agentd)
    }

    var host: String
}

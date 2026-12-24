import ActivityKit
import Foundation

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
        var blocked: Int?    // sessions paused by a plan's limit (newer agentd)
        var sessions: [Line]? // the lead first, then up to three more (newer agentd)
    }

    /// One session on the activity.
    struct Line: Codable, Hashable {
        var title: String
        var status: String // working | waiting | blocked | background | done | idle
        var step: String
        var done: Int
        var total: Int
        var queued: Int
        var steps: [String]? // its latest tool steps, or the background tasks it waits on
        var since: Int? // when that status began, unix seconds, for its timer (newer agentd)
        var until: Int? // blocked: when its limit resets, unix seconds, for a countdown
    }

    var host: String
    var url: String? // the machine's address (newer agentd): names can repeat, addresses can't
    var started: Int? // when agentd started it, unix seconds (newer agentd)

    /// The machine this card belongs to.
    func machine(in hosts: [Host]) -> Host? {
        if let url, let h = hosts.first(where: { $0.at(url) }) { return h }
        return hosts.first { ($0.own ?? $0.name) == host }
    }

    /// What the card calls its machine: the app's name for it, which tells namesakes apart.
    var label: String {
        let saved = UserDefaults.standard.data(forKey: "machines").flatMap { try? JSONDecoder().decode([Host].self, from: $0) } ?? []
        return url.flatMap { u in saved.first { $0.at(u) }?.name } ?? host
    }
}

import Foundation

/// A machine running agentd, as its /machines lists it.
struct Host: Codable, Identifiable, Hashable {
    var name: String
    var url: String // e.g. https://handy-beam.yashanand.dev
    var online: Bool
    var id: String { name }
}

extension Host {
    /// A standalone agentd lists only itself, while a tunnel can list a whole group.
    /// Ask independent pairings concurrently. A cached sibling can stand in for a down seed.
    static func discover(seeds: [String], previous: [Host],
                         fetch: @escaping @Sendable (String) async -> [Host]?) async -> [Host] {
        guard !seeds.isEmpty else { return previous }
        var reports: [String: [Host]] = [:]
        await withTaskGroup(of: (String, [Host]?).self) { group in
            for url in seeds { group.addTask { (url, await fetch(url)) } }
            for await (url, list) in group {
                if let list, !list.isEmpty { reports[url] = list }
            }
        }
        var found: [String: Host] = [:]
        for url in seeds {
            for var host in reports[url] ?? [] {
                if host.url.isEmpty { host.url = url }
                found[host.name] = host
            }
        }
        if reports.count < seeds.count {
            for old in previous where old.online && !seeds.contains(old.url) && found[old.name] == nil {
                if Task.isCancelled { return previous }
                if let list = await fetch(old.url) {
                    for host in list where !host.url.isEmpty && found[host.name] == nil { found[host.name] = host }
                }
            }
            if found.isEmpty { return previous }
            for old in previous where seeds.contains(old.url) && reports[old.url] == nil && found[old.name] == nil {
                found[old.name] = old
            }
        }
        return found.values.sorted { $0.name < $1.name }
    }
}

import Foundation

/// A machine running agentd, as its /machines lists it.
struct Host: Codable, Identifiable, Hashable {
    var name: String
    var url: String // e.g. https://handy-mybox.example.dev
    var online: Bool
    /// The name agentd gave itself, when another machine has it too and `name` tells them apart
    var own: String? = nil
    var id: String { name }

    /// The same machine, whatever form its URL came in.
    static func key(_ url: String) -> String { url.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }
    func at(_ url: String) -> Bool { Self.key(self.url) == Self.key(url) }

    /// As agentd reports it, before discovery told it apart from a namesake.
    var reported: Host {
        var h = self
        if let own { h.name = own; h.own = nil }
        return h
    }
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
        // By URL: two independent machines can have the same name (two boxes called "ubuntu")
        var found: [String: Host] = [:]
        for url in seeds {
            for var host in reports[url] ?? [] {
                if host.url.isEmpty { host.url = url }
                found[key(host.url)] = host
            }
        }
        if reports.count < seeds.count {
            for old in previous where old.online && !seeds.contains(old.url) && found[key(old.url)] == nil {
                if Task.isCancelled { return previous }
                if let list = await fetch(old.url) {
                    for host in list where !host.url.isEmpty && found[key(host.url)] == nil { found[key(host.url)] = host }
                }
            }
            if found.isEmpty { return previous }
            for old in previous where seeds.contains(old.url) && reports[old.url] == nil && found[key(old.url)] == nil {
                found[key(old.url)] = old.reported
            }
        }
        return distinct(Array(found.values))
    }

    /// Machines sharing a name get their address's first label after it ("ubuntu (box2)"), or
    /// the whole address when that doesn't tell them apart either.
    static func distinct(_ hosts: [Host]) -> [Host] {
        func label(_ h: Host) -> String? { URL(string: h.url)?.host()?.split(separator: ".").first.map(String.init) }
        let shared = Dictionary(grouping: hosts, by: \.name).filter { $0.value.count > 1 }
        return hosts.map { host in
            guard let group = shared[host.name], let place = URL(string: host.url)?.host() else { return host }
            let short = label(host)
            let unique = short != nil && short != host.name && group.filter { label($0) == short }.count == 1
            var h = host
            h.own = host.name
            h.name = "\(host.name) (\(unique ? short! : place))"
            return h
        }.sorted { $0.name < $1.name }
    }
}

import Foundation

@main struct UsageAndDiscovery {
    static func main() async {
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        precondition(untilReset(reset, at: reset.addingTimeInterval(-6960)) == "1h 56m")
        precondition(untilReset(reset, at: reset.addingTimeInterval(-480)) == "8m")
        precondition(untilReset(reset, at: reset) == "0m")
        precondition(roughlyUntil(reset, at: reset) == "0m")

        let a = Host(name: "a", url: "https://a.invalid", online: true)
        let b = Host(name: "b", url: "https://b.invalid", online: true)
        let both = await Host.discover(seeds: [b.url, a.url], previous: []) { url in
            [Host(name: url == a.url ? "a" : "b", url: "", online: true)]
        }
        precondition(both == [a, b])
        let partial = await Host.discover(seeds: [a.url, b.url], previous: both) { $0 == a.url ? [a] : nil }
        precondition(partial == both)
        let fallback = await Host.discover(seeds: [a.url], previous: both) { $0 == b.url ? [b, a] : nil }
        precondition(fallback == both)
        let removed = await Host.discover(seeds: [a.url], previous: both) { _ in [a] }
        precondition(removed == [a])

        // Two independent machines with the same name both show, told apart by their address
        let boxes = ["https://box1.example.dev", "https://box2.example.dev"]
        let ubuntu = await Host.discover(seeds: boxes, previous: []) { _ in [Host(name: "ubuntu", url: "", online: true)] }
        precondition(ubuntu.map(\.name) == ["ubuntu (box1)", "ubuntu (box2)"])
        precondition(ubuntu.allSatisfy { $0.own == "ubuntu" })
        // One of them down: its cached entry stands in, under the same name
        let down = await Host.discover(seeds: boxes, previous: ubuntu) { $0 == boxes[0] ? [Host(name: "ubuntu", url: "", online: true)] : nil }
        precondition(down == ubuntu)
        // The first label is the name too: the whole address
        let same = ["https://ubuntu.a.dev", "https://ubuntu.b.dev"]
        let named = await Host.discover(seeds: same, previous: []) { _ in [Host(name: "ubuntu", url: "", online: true)] }
        precondition(named.map(\.name) == ["ubuntu (ubuntu.a.dev)", "ubuntu (ubuntu.b.dev)"])
    }
}

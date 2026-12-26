import ActivityKit
import Foundation
import Network
import Observation
import SwiftUI
import WidgetKit

/// How the app can reach a machine right now. Sending needs .online.
enum Reach: Equatable {
    case online, connecting, unreachable, offline, noInternet

    var label: String {
        switch self {
        case .online: "online"
        case .connecting: "connecting"
        case .unreachable: "not responding"
        case .offline: "offline"
        case .noInternet: "no internet"
        }
    }

    var color: Color {
        switch self {
        case .online: .green
        case .connecting: .orange
        case .unreachable, .noInternet: .red
        case .offline: .gray
        }
    }
}

/// Every machine and its sessions, kept live over each machine's /events stream while the
/// app is in front. The last known state is saved, so the app opens instantly with it.
@MainActor @Observable
final class Store {
    private(set) var hosts: [Host] { didSet { registerLiveActivity() } }
    private(set) var states: [String: HostState]
    /// When each machine last had session activity (unix seconds), from its sessions and its
    /// history; the pills go most recently used first.
    private(set) var used: [String: Int]
    /// Home's New session and Settings sheets, also opened from the menu bar (⌘N, ⌘,).
    var showNew = false
    var showSettings = false
    /// Sessions you just closed: off the list at once, while agentd closes them.
    private(set) var closing: Set<String> = []
    /// Each opened chat's messages, so reopening one shows them at once.
    var messages: [String: [Message]] = [:]
    /// The newest message you've seen in each session, for unread dots and where a chat opens.
    private(set) var seen: [String: String]
    /// Unsent replies per session, kept across leaving the chat and relaunching.
    var drafts: [String: String] // saved on leaving the app, not per keystroke
    /// Your answers to the choices of a session's last question, until you send them (by the
    /// question's words: see Asks.picks), saved like drafts.
    var answered: [String: [String: Answer]]
    /// Drafts and answers carry on across devices: the session's machine keeps each (agentd
    /// /draft) and the newest edit wins. When each was last typed, anywhere, and which are
    /// typed here and not on their machine yet (the machine's name); both saved.
    @ObservationIgnored private var draftAt: [String: Int] = [:]
    @ObservationIgnored private var unsent: [String: String] = [:]
    @ObservationIgnored private var uploads: [String: Task<Void, Never>] = [:]
    /// Photos pasted into a session's reply, until it's sent (not saved: they're images)
    var photos: [String: [Photo]] = [:]
    /// Each machine's Claude usage (limits are the account's, tokens the machine's).
    var usage: [String: Usage] = [:]
    /// Published builds, newest first (any machine's /releases).
    private(set) var releases: [Release] = []
    /// Every model a session can run, with its scores (any machine's /catalog: they all build
    /// the same one).
    private(set) var catalog: Catalog? { didSet { if catalog != oldValue { Self.save("catalog", catalog) } } }
    private var catalogAt = Date.distantPast
    /// New models near the top, from any machine, that you haven't dismissed.
    private(set) var modelAlerts: [String] = []
    /// Dismissed here: a machine that was offline then still lists them.
    private var dismissedModels: Set<String> { didSet { Self.save("dismissedModels", dismissedModels) } }
    /// The Models screen, and what to show in it first.
    var showModels = false
    var modelsFocus: ModelsFocus?
    /// A chat to open, e.g. from a tapped notification.
    var opening: Route?
    /// The chat on screen, so its own notifications don't banner over it.
    var visible: String?
    /// The "Handy" Shortcut works (you said so in the setup).
    var jumpReady: Bool { didSet { Self.save("jumpShortcut", jumpReady) } }
    /// Shows the Jump in setup, e.g. after Shortcuts reported the Shortcut missing.
    var jumpSetup = false
    /// A machine is paired (Config), or the demo is on: otherwise the app shows Welcome.
    var paired = !Config.pairings.isEmpty
    /// Why a pairing link didn't pair, shown as an alert.
    var pairError: String?
    /// This phone's token for ordinary notifications, handed to every machine.
    var deviceToken: String? { didSet { registerDevice() } }

    static let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    var update: Release? { releases.first.flatMap { $0.build > Self.build ? $0 : nil } }

    /// How each machine's connection is doing, while the app is in front: the last few
    /// round trips (ms), the Cloudflare edge, and since when its stream has been up.
    private(set) var pings: [String: [Double]] = [:]
    private(set) var edges: [String: String] = [:]
    private(set) var connectedSince: [String: Date] = [:]
    /// Each machine's hardware (GET /info), and when it was fetched (uptime counts from then).
    private(set) var infos: [String: MachineInfo] { didSet { Self.save("infos", infos) } }
    private(set) var infoAt: [String: Date] = [:]
    /// What's off on each machine, and how to turn it on (none from an agentd before /setup).
    private(set) var setups: [String: MachineSetup] = [:]
    /// Whether a machine has a feature: true too when its agentd predates /setup, as before.
    func has(_ host: Host, _ feature: String) -> Bool { setups[host.name]?.features[feature] ?? true }
    /// Each machine's CPU, GPU, memory and disk use, from its stream (sent when it moves).
    private(set) var loads: [String: Load] = [:]
    /// This phone's network: Wi‑Fi, Cellular, Wired; Low Data mode; metered.
    private(set) var network = NetPath()

    struct NetPath: Equatable {
        var kind = "Unknown"
        var lowData = false
        var expensive = false
    }

    /// The round trip to a machine: the median of the last three pings.
    func latency(_ host: Host) -> Int? {
        guard let p = pings[host.name], !p.isEmpty else { return nil }
        return Int(p.sorted()[p.count / 2].rounded())
    }

    /// Online but slow: its dot turns orange.
    func slow(_ host: Host) -> Bool { link(host) == .online && (latency(host) ?? 0) > 300 }

    /// The colour of a machine's dot, everywhere it's shown.
    func dot(_ host: Host) -> Color { slow(host) ? .orange : link(host).color }

    /// When the machine was last heard from (any event, or the drop of its stream).
    func lastHeard(_ host: Host) -> Date? { lastEvent[host.name] }

    private var connected: Set<String> = []
    /// Machines whose stream has been down longer than the grace period.
    private var stale: Set<String> = []
    private var internet = true
    private var lastEvent: [String: Date] = [:]
    private var streams: [String: Task<Void, Never>] = [:]
    private var loops: [Task<Void, Never>] = []
    private let monitor = NWPathMonitor()
    private static let grace: TimeInterval = 15

    init() {
        hosts = Self.load("machines") ?? []
        states = Self.load("states") ?? [:]
        used = Self.load("used") ?? [:]
        seen = Self.load("seen") ?? [:]
        drafts = Self.load("drafts") ?? [:]
        answered = Self.load("answered") ?? [:]
        draftAt = Self.load("draftAt") ?? [:]
        unsent = Self.load("unsent") ?? [:]
        jumpReady = Self.load("jumpShortcut") ?? false
        releases = Self.distinct(Self.load("releases") ?? [])
        infos = Self.load("infos") ?? [:]
        usage = Self.load("usage") ?? [:]
        catalog = Self.load("catalog")
        dismissedModels = Self.load("dismissedModels") ?? []
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            var n = NetPath(lowData: path.isConstrained, expensive: path.isExpensive)
            n.kind = path.usesInterfaceType(.wifi) ? "Wi‑Fi" : path.usesInterfaceType(.cellular) ? "Cellular"
                : path.usesInterfaceType(.wiredEthernet) ? "Wired" : up ? "Other" : "None"
            Task { @MainActor in
                self?.internet = up
                if self?.network != n { withAnimation(motion) { self?.network = n } }
            }
        }
        monitor.start(queue: .main)
        registerLiveActivity()
    }

    /// Hands agentd the Live Activity tokens, for the machines that are online. Owned here,
    /// not by a screen: when agentd starts the activity, iOS wakes the app in the background
    /// only to deliver its update token, and no screen loads then.
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var activityHosts: [Host] = []

    /// This device, to agentd: each iPhone and iPad has its own Live Activity.
    private static let device = UIDevice.current.identifierForVendor?.uuidString ?? ""

    private func registerLiveActivity() {
        let online = hosts.filter(\.online)
        guard Demo.screen == nil, online != activityHosts else { return }
        activityHosts = online
        activityTask?.cancel()
        activityTask = online.isEmpty ? nil : Task { await LiveActivity.register(online, device: Self.device) }
    }

    func link(_ host: Host) -> Reach {
        if !internet { return .noInternet }
        if !host.online { return .offline }
        if connected.contains(host.name) { return .online }
        return stale.contains(host.name) ? .unreachable : .connecting
    }

    func unread(_ agent: Agent) -> Bool {
        guard let last = agent.last, let s = seen[agent.id] else { return false }
        return last != s
    }

    func markSeen(_ agentID: String, _ messageID: String, on host: Host) {
        guard seen[agentID] != messageID else { return }
        seen[agentID] = messageID
        Self.save("seen", seen)
        // Read: it leaves the Live Activity too, which keeps finished sessions until you read them
        if Demo.screen == nil { Task { try? await API(host: host).seen(agentID, upTo: messageID) } }
    }

    /// The app came to the front: find machines, connect, and watch for silence.
    func activate() {
        deactivate()
        guard Demo.screen == nil else { return }
        let online = hosts.filter(\.online)
        Task { await LiveActivity.reportGone(online, device: Self.device) }
        Task {
            // A device token can arrive before StoreKit. Resend it with the proof,
            // even if the list of machines and the token haven't changed.
            guard await AppProof.load(), Demo.screen == nil else { return }
            if deviceToken != nil {
                registerDevice()
            } else if let start = Activity<AgentsAttributes>.pushToStartToken {
                for host in hosts where host.online {
                    try? await API(host: host).registerPush(kind: "start", token: start.hex, label: host.name, device: Self.device)
                }
            }
        }
        let now = Date()
        for host in hosts { lastEvent[host.name] = now }
        loops = [
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.discover()
                    await self?.loadInstances()
                    await self?.loadCatalog()
                    try? await Task.sleep(for: .seconds(60))
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    self?.checkStale()
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.loadUsage()
                    try? await Task.sleep(for: .seconds(60))
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.pingAll()
                    try? await Task.sleep(for: .seconds(30)) // every ping wakes the radio
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.loadInfos()
                    try? await Task.sleep(for: .seconds(5 * 60))
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.loadReleases()
                    try? await Task.sleep(for: .seconds(15 * 60))
                }
            },
        ]
        connect()
    }

    /// The app left the front: drop the streams quietly (iOS would cut them anyway) and save.
    func deactivate() {
        loops.forEach { $0.cancel() }
        streams.values.forEach { $0.cancel() }
        loops = []
        streams = [:]
        connected = []
        stale = []
        connectedSince = [:]
        Self.save("states", states)
        Self.save("used", used)
        Self.save("drafts", drafts)
        Self.save("answered", answered)
        flushDrafts()
    }

    /// Independent pairings contribute separate lists. Don't let an older discovery
    /// replace a new pairing or reconnect after the app went into the background.
    func discover(fresh: Bool = false) async {
        guard Demo.screen == nil else { return }
        let seeds = Config.seeds
        let list = await Host.discover(seeds: seeds, previous: hosts) { url in
            try? await API(url: url).machines(fresh: fresh)
        }
        guard !Task.isCancelled, Demo.screen == nil, seeds == Config.seeds, !loops.isEmpty else { return }
        if list != hosts {
            for old in hosts where list.contains(where: { $0.name == old.name && $0.url != old.url }) {
                streams.removeValue(forKey: old.name)?.cancel()
                connected.remove(old.name)
            }
            withAnimation(motion) {
                hosts = list
                // A machine that's gone (or now goes by another name) takes its sessions with it
                states = states.filter { name, _ in list.contains { $0.name == name } }
            }
            Self.save("machines", hosts)
            registerDevice()
            Task { await loadUsage() }
        }
        connect()
    }

    func loadUsage() async {
        // Only Home shows it: no polling behind an open chat
        if Demo.screen != nil || visible != nil { return }
        await withTaskGroup(of: (String, Usage?).self) { group in
            for host in hosts where host.online {
                group.addTask { (host.name, try? await API(host: host).usage()) }
            }
            let before = UsageSummary(usage)
            var changed = false
            for await (name, u) in group {
                if let u, usage[name] != u { usage[name] = u; changed = true }
            }
            // A machine that's gone takes its last report with it (its limits would never move again)
            for name in usage.keys where host(named: name) == nil { usage[name] = nil; changed = true }
            if changed {
                Self.save("usage", usage) // the card shows the last numbers at launch and offline
                // The lock-screen usage widgets, only when what they show moved
                let after = UsageSummary(usage)
                if after.accounts.first?.limits != before.accounts.first?.limits || after.alert != before.alert {
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
        }
    }

    /// The catalog, at most every 30 minutes (machines rebuild it every 6 hours), and the
    /// new-model alerts of every online machine.
    func loadCatalog(force: Bool = false) async {
        guard Demo.screen == nil, force || Date().timeIntervalSince(catalogAt) > 1800 else { return }
        var alerts: [String] = []
        var got: Catalog?
        for host in hosts where host.online {
            guard let c = try? await API(host: host).catalog() else { continue }
            if got == nil || c.updated > got!.updated { got = c }
            alerts += (c.alerts ?? []).filter { !alerts.contains($0) }
        }
        guard let got else { return }
        catalogAt = .now
        catalog = got
        let shown = alerts.filter { id in !dismissedModels.contains(id) && got.models.contains { $0.id == id } }
        if shown != modelAlerts { withAnimation(motion) { modelAlerts = shown } }
    }

    func model(_ id: String) -> Catalog.Entry? { catalog?.models.first { $0.id == id } }

    /// Plans with no room right now, whose models aren't worth suggesting: ChatGPT's limit hit,
    /// OpenRouter's credit gone, a Claude limit used up.
    var fullPlans: Set<String> {
        let usage = UsageSummary(self.usage)
        var full = Set(usage.plans.filter { $0.limitedSince != nil || ($0.balance ?? 1) <= 0 }.map(\.plan))
        if usage.accounts.contains(where: { $0.limits.contains { $0.percent >= 99.5 && ($0.resets ?? .distantPast) > .now } }) {
            full.insert("claude")
        }
        return full
    }

    /// Opens New session on a model: it becomes the model new sessions start on.
    func tryModel(_ id: String) {
        UserDefaults.standard.set(id, forKey: "model") // ProjectView's @AppStorage
        let wait = showModels
        showModels = false
        // One sheet at a time: New session once Models has gone
        Task {
            if wait { try? await Task.sleep(for: .milliseconds(450)) }
            showNew = true
        }
    }

    /// Takes a new model's card off Home, here and on every machine.
    func dismissModel(_ id: String) {
        dismissedModels.insert(id)
        withAnimation(motion) { modelAlerts.removeAll { $0 == id } }
        for host in hosts where host.online {
            Task { try? await API(host: host).dismissModel(id) }
        }
    }

    /// Every machine's EC2 instance, from any online machine (for Terminate and its details).
    private(set) var instances: [Instance] = []

    func loadInstances() async {
        for host in hosts where host.online && has(host, "spawn") {
            if let list = try? await API(host: host).instances() {
                if list != instances { instances = list }
                return
            }
        }
    }

    func instance(_ name: String) -> Instance? { instances.first { $0.name == name } }

    /// A machine op (spawn, terminate, update, publish), with the machine running it.
    struct HostOp: Identifiable, Hashable {
        let host: Host
        let op: Op
        var id: String { op.id }
    }

    /// Every machine's ops, running ones first, newest first within.
    var ops: [HostOp] {
        hosts.flatMap { h in (states[h.name]?.ops ?? []).filter { !dismissing.contains($0.id) }.map { HostOp(host: h, op: $0) } }
            .sorted { ($0.op.running ? 1 : 0, $0.op.started) > ($1.op.running ? 1 : 0, $1.op.started) }
    }

    /// An online machine to run a spawn or termination: a connected one first, never `except`
    /// (a machine can't terminate itself).
    func driver(except: String? = nil) -> Host? {
        let candidates = hosts.filter { $0.online && $0.name != except && has($0, "spawn") }
        let confirmed = candidates.filter { setups[$0.name]?.features["spawn"] == true }
        let eligible = confirmed.isEmpty ? candidates : confirmed
        return eligible.first { connected.contains($0.name) } ?? eligible.first
    }

    func spawn(name: String, region: String, type: String, disk: Int) async throws {
        guard let host = driver() else { throw APIError(errorDescription: "No machine is online to spawn it") }
        let id = try await API(host: host).spawn(name: name, region: region, type: type, disk: disk)
        LiveActivity.start(op: id, kind: "spawn", name: name, on: host)
        await reload(host)
    }

    func terminate(_ name: String) async throws {
        guard let host = driver(except: name) else { throw APIError(errorDescription: "Another machine must be online to terminate \(name)") }
        let id = try await API(host: host).terminate(name: name)
        LiveActivity.start(op: id, kind: "terminate", name: name, on: host)
        await reload(host)
    }

    /// Updates a machine (kind "machine") or publishes the dev images from it (kind "image").
    /// The machine runs it itself, so it must be online.
    func update(_ host: Host, kind: String) async throws {
        let id = try await API(host: host).update(kind: kind)
        LiveActivity.start(op: id, kind: kind == "image" ? "image" : "update", name: host.name, on: host)
        await reload(host)
    }

    /// A machine's state, fetched now instead of waiting for its stream.
    private func reload(_ host: Host) async {
        if let s = try? await API(host: host).state() { withAnimation(motion) { update(host.name, s) } }
    }

    /// Ops dismissed here and not yet gone from their machine's state: they leave at once.
    private(set) var dismissing: Set<String> = []

    /// Like closing a session: the card leaves at once, animated, and comes back if the
    /// machine refuses.
    func dismiss(_ item: HostOp) {
        withAnimation(motion) { _ = dismissing.insert(item.op.id) }
        if Demo.screen != nil { return }
        Task {
            do { try await API(host: item.host).dismiss(op: item.op.id) } catch { withAnimation(motion) { _ = dismissing.remove(item.op.id) } }
        }
    }

    /// One-off fetch, for pull to refresh and right after starting a session.
    func refresh() async {
        await discover()
        Task { await loadUsage() }
        Task { await loadInstances() }
        Task { await loadCatalog(force: true) }
        await withTaskGroup(of: Void.self) { group in
            for host in hosts where host.online { group.addTask { await self.reload(host) } }
        }
    }

    /// Follow-up builds that shipped with the same notes count as one release: the first
    /// build with those notes (newest first in, newest first out).
    static func distinct(_ releases: [Release]) -> [Release] {
        var out: [Release] = []
        for r in releases {
            if let last = out.last, last.notes.trimmingCharacters(in: .whitespacesAndNewlines) == r.notes.trimmingCharacters(in: .whitespacesAndNewlines) {
                out[out.count - 1] = r // an older build with the same notes: keep the older one
            } else {
                out.append(r)
            }
        }
        return out
    }

    func loadReleases() async {
        for host in hosts where host.online {
            if let fetched = try? await API(host: host).releases() {
                let r = Self.distinct(fetched)
                if r != releases {
                    releases = r
                    Self.save("releases", r)
                }
                return
            }
        }
    }

    /// Hands the notification token to every machine (each sends its own sessions' alerts).
    private func registerDevice() {
        guard Demo.screen == nil, let token = deviceToken else { return }
        for host in hosts where host.online {
            Task { try? await API(host: host).registerPush(kind: "device", token: token, label: host.name) }
        }
    }

    /// Recent sessions across machines, running or closed, newest first.
    func history(cwd: String? = nil, on only: Host? = nil, limit: Int = 30) async -> [(Host, Past)] {
        var out: [(Host, Past)] = []
        await withTaskGroup(of: (Host, [Past]).self) { group in
            for host in hosts where host.online && (only == nil || only == host) {
                group.addTask { (host, (try? await API(host: host).history(cwd: cwd, limit: limit)) ?? []) }
            }
            for await (host, list) in group {
                out += list.map { (host, $0) }
                if let newest = list.map(\.updated).max() { markUsed(host.name, newest) }
            }
        }
        return out.sorted { $0.1.updated > $1.1.updated }
    }

    func host(named name: String) -> Host? { hosts.first { $0.name == name } }

    /// The machines, most recently used first (then by name), for the pills.
    var hostsByUse: [Host] {
        hosts.sorted { (used[$0.name] ?? 0, $1.name) > (used[$1.name] ?? 0, $0.name) }
    }

    private func markUsed(_ name: String, _ at: Int) {
        if at > used[name] ?? 0 { used[name] = at }
    }

    /// Clones being asked for, before the machine's state shows them (host name + owner/name).
    private(set) var cloning: Set<String> = []

    /// Starts cloning a GitHub repo on a machine. It's in the state's clones while it runs,
    /// then in repos (agentd lists it before answering, so the state fetched next has it).
    func clone(_ repo: String, on host: Host) async throws {
        withAnimation(motion) { _ = cloning.insert(host.name + repo) }
        defer { withAnimation(motion) { _ = cloning.remove(host.name + repo) } }
        try await API(host: host).clone(repo)
        await reload(host)
    }

    /// Whether a machine is cloning a repo: asked here, or running there.
    func isCloning(_ repo: String, on host: Host) -> Bool {
        cloning.contains(host.name + repo) || (states[host.name]?.clones ?? []).contains { $0.repo == repo && $0.error == nil }
    }

    /// Why a machine's last clone of a repo failed, if it did.
    func cloneError(_ repo: String, on host: Host) -> String? {
        cloning.contains(host.name + repo) ? nil : states[host.name]?.clones?.first { $0.repo == repo }?.error
    }

    private func connect() {
        for host in hosts where host.online && streams[host.name] == nil {
            lastEvent[host.name] = lastEvent[host.name] ?? Date()
            streams[host.name] = Task { [weak self] in await self?.stream(host) }
        }
        for (name, task) in streams where !hosts.contains(where: { $0.name == name && $0.online }) {
            task.cancel()
            streams[name] = nil
            connected.remove(name)
        }
    }

    private func stream(_ host: Host) async {
        var backoff: Double = 0.5
        while !Task.isCancelled {
            do {
                for try await event in API(host: host).events() {
                    backoff = 0.5
                    lastEvent[host.name] = Date()
                    if connected.insert(host.name).inserted {
                        connectedSince[host.name] = Date()
                        if infos[host.name] == nil || Date().timeIntervalSince(infoAt[host.name] ?? .distantPast) > 300 {
                            Task { await loadInfo(host) }
                        }
                    }
                    stale.remove(host.name)
                    if event.name == "state", let s = try? JSONDecoder().decode(HostState.self, from: event.data) {
                        update(host.name, s)
                    } else if event.name == "drafts", let d = try? JSONDecoder().decode([String: Draft].self, from: event.data) {
                        receive(d, from: host)
                    } else if event.name == "load", let l = try? JSONDecoder().decode(Load.self, from: event.data), loads[host.name] != l {
                        withAnimation(motion) { loads[host.name] = l }
                    }
                }
            } catch {}
            if connected.remove(host.name) != nil { // grace runs from the drop
                lastEvent[host.name] = Date()
                connectedSince[host.name] = nil
            }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 8)
        }
    }

    func setDraft(_ text: String, for key: String, on host: Host) {
        let new = text.isEmpty ? nil : text
        guard drafts[key] != new else { return }
        drafts[key] = new
        edited(key, on: host)
    }

    func setAnswered(_ new: [String: Answer]?, for id: String, on host: Host) {
        guard answered[id] != new else { return }
        answered[id] = new
        edited("answers:" + id, on: host)
    }

    /// Sends it once you pause.
    private func edited(_ key: String, on host: Host) {
        guard Demo.screen == nil else { return }
        draftAt[key] = max(Int(Date().timeIntervalSince1970 * 1000), (draftAt[key] ?? 0) + 1)
        unsent[key] = host.name
        uploads[key]?.cancel()
        uploads[key] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { await self?.upload(key) }
        }
    }

    private func upload(_ key: String) async {
        guard let name = unsent[key], let host = hosts.first(where: { $0.name == name }), let at = draftAt[key] else { return }
        var text = drafts[key] ?? ""
        if key.hasPrefix("answers:") {
            let answers = answered[String(key.dropFirst("answers:".count))]
            text = answers.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        guard (try? await API(host: host).draft(key, text, at: at)) != nil else { return }
        if draftAt[key] == at { unsent[key] = nil }
    }

    private func receive(_ remote: [String: Draft], from host: Host) {
        for (key, d) in remote where d.at > draftAt[key] ?? 0 {
            draftAt[key] = d.at
            unsent[key] = nil
            uploads[key]?.cancel()
            withAnimation(motion) {
                if key.hasPrefix("answers:") {
                    answered[String(key.dropFirst("answers:".count))] = try? JSONDecoder().decode([String: Answer].self, from: Data(d.text.utf8))
                } else {
                    drafts[key] = d.text.isEmpty ? nil : d.text
                }
            }
        }
        // Typed while it was out of reach
        for (key, name) in unsent where name == host.name { Task { await upload(key) } }
    }

    /// Leaving the app: what you just typed goes now, so it's there when you pick up another device.
    private func flushDrafts() {
        Self.save("draftAt", draftAt)
        Self.save("unsent", unsent)
        guard !unsent.isEmpty else { return }
        let background = UIApplication.shared.beginBackgroundTask()
        let keys = Array(unsent.keys)
        Task {
            await withTaskGroup(of: Void.self) { group in
                for key in keys { group.addTask { await self.upload(key) } }
            }
            Self.save("unsent", unsent)
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    /// Times a ping to every online machine; the dot and the numbers move smoothly.
    private func pingAll() async {
        await withTaskGroup(of: (String, Double, String?)?.self) { group in
            for host in hosts where host.online {
                group.addTask {
                    guard let r = try? await API(host: host).ping() else { return nil }
                    return (host.name, r.ms, r.edge)
                }
            }
            for await r in group {
                guard let r else { continue }
                let (name, ms, edge) = r
                withAnimation(motion) {
                    pings[name] = Array(((pings[name] ?? []) + [ms]).suffix(3))
                    if let edge, edges[name] != edge { edges[name] = edge }
                }
            }
        }
    }

    private func loadInfos() async {
        await withTaskGroup(of: Void.self) { group in
            for host in hosts where host.online { group.addTask { await self.loadInfo(host) } }
        }
    }

    @ObservationIgnored private var loadingInfo: Set<Host> = []

    /// Activation and the first stream event may both request the same machine.
    private func loadInfo(_ host: Host) async {
        guard loadingInfo.insert(host).inserted else { return }
        defer { loadingInfo.remove(host) }
        async let info = API(host: host).info()
        if let s = try? await API(host: host).setup(), setups[host.name] != s {
            withAnimation(motion) { setups[host.name] = s }
        }
        guard let i = try? await info else { return }
        withAnimation(motion) {
            if infos[host.name] != i { infos[host.name] = i }
            infoAt[host.name] = Date()
        }
    }

    private func update(_ name: String, _ s: HostState) {
        lastEvent[name] = Date()
        // A session we haven't seen before starts read: only what arrives later is new.
        var first = false
        for a in s.sessions where seen[a.id] == nil {
            if let last = a.last { seen[a.id] = last; first = true }
        }
        if first { Self.save("seen", seen) }
        // A spawn or termination just finished: the machine list changed, ask now rather than
        // at the next minute's discover
        let before = states[name]?.ops ?? []
        if (s.ops ?? []).contains(where: { op in
            ["spawn", "terminate"].contains(op.kind) && !op.running && before.contains { $0.id == op.id && $0.running }
        }) {
            Task { await discover(fresh: true) }
        }
        if let newest = s.sessions.compactMap(\.updated).max() { markUsed(name, newest) }
        if states[name] != s { states[name] = s }
        let open = Set(states.values.flatMap { $0.sessions.map(\.id) })
        if !closing.isSubset(of: open) { closing.formIntersection(open) }
        let ops = Set(states.values.flatMap { ($0.ops ?? []).map(\.id) })
        if !dismissing.isSubset(of: ops) { dismissing.formIntersection(ops) }
    }

    /// Closes a session. It leaves the list straight away; if agentd can't close it, it comes back.
    func close(_ id: String, on host: Host) {
        closing.insert(id)
        Task {
            do { try await API(host: host).close(id) } catch { withAnimation { _ = closing.remove(id) } }
        }
    }

    private func checkStale() {
        let now = Date()
        var next: Set<String> = []
        for host in hosts where host.online && !connected.contains(host.name) {
            if now.timeIntervalSince(lastEvent[host.name] ?? now) > Self.grace { next.insert(host.name) }
        }
        if next != stale { stale = next }
    }

    /// Fills the store with Demo data instead of connecting (CI screenshots).
    func loadDemo(_ screen: String) {
        hosts = [Demo.host]
        states = ["us-east-1": Demo.state(busy: screen == "busy" || screen == "first" || screen == "steps", background: screen == "background", blocked: screen == "blocked")]
        let prompt = Demo.messages[0]
        switch screen {
        case "first": messages = ["s1": [prompt]]
        case "older": messages = ["s1": Array(Demo.older.suffix(80))]
        case "steps": messages = ["s1": Array(Demo.steps.suffix(80))]
        case "asks":
            messages = ["s1": Demo.messages + [Demo.question]]
            answered = ["s1": Demo.asks.saving(picks: [0: [0], 2: [1]], into: [:])]
        case "blocked":
            messages = ["s1": Demo.messages + [Demo.limitError]]
            catalog = Demo.catalog
        case "reply": messages = ["s1": [prompt, Message(id: "r1", role: "assistant", text: "On it: running it 20 times first.")]]
        default: messages = ["s1": Demo.messages]
        }
        seen = ["s1": screen == "reply" ? prompt.id : screen == "asks" ? "q1" : screen == "blocked" ? "e1" : screen == "steps" ? "t399" : "m6", "s2": "x1"]
        jumpReady = true
        connected = ["us-east-1"]
        usage = ["us-east-1": Demo.usage]
        pings = ["us-east-1": [42, 38, 45]]
        edges = ["us-east-1": "IAD"]
        connectedSince = ["us-east-1": Date().addingTimeInterval(-3 * 3600 - 720)]
        infos = ["us-east-1": Demo.info]
        infoAt = ["us-east-1": Date()]
        loads = ["us-east-1": Demo.load]
        network = NetPath(kind: "Wi‑Fi")
        if screen == "new" {
            hosts = [Demo.host, Demo.host2]
            states["gpu-box"] = Demo.state2
            states["us-east-1"]?.clones = [Clone(repo: "acme/infra", path: "/home/me/code/acme/infra")]
            connected.insert("gpu-box")
            used = ["us-east-1": Int(Date().timeIntervalSince1970) - 90, "gpu-box": Int(Date().timeIntervalSince1970) - 7200]
        }
        if screen == "spawn" || screen == "opmotion" {
            states["us-east-1"]?.ops = Demo.ops
            instances = Demo.instances
        }
    }

    /// Demo.live: the session starts or finishes a turn.
    func demoBusy(_ busy: Bool, last: String = "m6") {
        states["us-east-1"] = Demo.state(busy: busy, last: last)
    }

    /// Lands in the agent's tmux pane via the "Handy" Shortcut, which opens the Rootshell
    /// profile named like the machine (so its key is used) with the attach command.
    func jump(_ agent: Agent, on host: Host) {
        guard let attach = agent.attach else { return }
        runJump(attach, on: host)
    }

    /// Lands in a project without starting a session: its tmux window if one is open there,
    /// else a new window in the most recent tmux session (or a new tmux session) at its path.
    func jump(to path: String, on host: Host) {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command: String
        if let window = states[host.name]?.windows.first(where: { $0.path == path }) {
            command = "tmux attach -t \(q(window.target))"
        } else {
            let name = (path as NSString).lastPathComponent
            command = "p=$(tmux new-window -P -F '#{pane_id}' -c \(q(path))) && tmux attach -t \"$p\" || tmux new-session -A -s \(q(name)) -c \(q(path))"
        }
        runJump(command, on: host)
    }

    /// Runs the "Handy" Shortcut with `{"profile": <machine>, "command": …}`. If Shortcuts
    /// can't find it, it calls back handy://jump-missing and the app shows the setup.
    func runJump(_ command: String, on host: Host) {
        guard let input = try? JSONEncoder().encode(["profile": host.name, "command": command]) else { return }
        var c = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        c.queryItems = [
            .init(name: "name", value: "Handy"),
            .init(name: "input", value: "text"),
            .init(name: "text", value: String(decoding: input, as: UTF8.self)),
            .init(name: "x-error", value: "handy://jump-missing"),
        ]
        if let url = c.url { UIApplication.shared.open(url) }
    }

    /// handy:// links: jump-missing (from Shortcuts), pair?url=…&token=… (agentd setup's QR code).
    func handle(_ url: URL) {
        guard url.scheme == "handy" else { return }
        if url.host() == "jump-missing" {
            jumpReady = false
            jumpSetup = true
        }
        if url.host() == "pair", let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let base = q.first(where: { $0.name == "url" })?.value, let token = q.first(where: { $0.name == "token" })?.value {
            Task { await checkPair(url: base, token: token) }
        }
    }

    /// A pairing from a link, kept only once agentd answers with its token (as Welcome checks a typed one).
    private func checkPair(url: String, token: String) async {
        let base = url.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        Config.pair(url: base, token: token)
        do {
            _ = try await API(url: base).machines(fresh: true)
            pair(url: base, token: token)
        } catch {
            Config.unpair(url: base)
            withAnimation(motion) { pairError = "Couldn't reach agentd there: \(error.localizedDescription)" }
        }
    }

    /// Pairs a machine (from the QR code or typed in) and finds the rest it knows.
    func pair(url: String, token: String) {
        Config.pair(url: url, token: token)
        if Demo.screen != nil { leaveDemo() }
        withAnimation(motion) { paired = true }
        if loops.isEmpty {
            activate()
            Notifications.setUp()
        } else {
            Task { await discover(fresh: true) }
        }
    }

    /// Welcome's Try the demo: the sample data screenshots use, until you pair.
    func startDemo() {
        deactivate()
        UserDefaults.standard.set("list", forKey: "demo")
        UserDefaults.standard.set(true, forKey: "welcomeDemo")
        loadDemo("list")
        withAnimation(motion) { paired = true }
    }

    func leaveDemo() {
        UserDefaults.standard.removeObject(forKey: "demo")
        UserDefaults.standard.removeObject(forKey: "welcomeDemo")
        hosts = Self.load("machines") ?? []
        states = Self.load("states") ?? [:]
        messages = [:]
        usage = Self.load("usage") ?? [:]
        infos = Self.load("infos") ?? [:]
        seen = Self.load("seen") ?? [:]
        jumpReady = Self.load("jumpShortcut") ?? false
        loads = [:]
        pings = [:]
        edges = [:]
        infoAt = [:]
        connectedSince = [:]
        connected = []
        withAnimation(motion) { paired = !Config.pairings.isEmpty }
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func save<T: Encodable>(_ key: String, _ value: T) {
        guard Demo.screen == nil else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }
}

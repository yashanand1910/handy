import Foundation
import UIKit

struct Agent: Codable, Identifiable, Hashable {
    let id: String
    let cwd: String
    let target: String?
    let title: String?
    let attach: String?
    let status: String // working | waiting | idle
    let prompt: String?
    let activity: String?
    let done: Int
    let total: Int
    let queued: [String]?
    var queuedThreads: [String]? = nil // each queued reply's thread ("" outside threads), in order
    let failed: [String]? // replies that never arrived; retry or delete
    let last: String? // newest user or assistant message id
    let todos: [Todo]?
    let updated: Int?
    let frontend: String? // nvim | terminal | background
    var model: String? = nil // of the latest reply, e.g. "Fable 5.2"
    var modelId: String? = nil // the model it's on: the latest reply's, or the one just chosen
    var effort: String? = nil  // sessions agentd runs: the effort chosen for it; nil for the default
    var permit: [Choice]? = nil // answers to its open permission prompt
    var asks: String? = nil // its turn ended on a question for you: it, in a few words
    var threads: Int? = nil // how many threads you've started in it; nil before the first
    var background: [String]? = nil // tasks it left running in the background, oldest first
    /// The PRs, issues, runs, Linear tickets and marshal integrations it's about, newest mention
    /// first, written as links or not (agentd resolves "CED-2654", "cedana#1014", its branch's PR)
    var links: [String]? = nil
    /// When what it's doing now began (unix seconds): the turn while working, its last message
    /// while it waits on background tasks or on you. For the elapsed time; nil when idle.
    var since: Int? = nil
    /// Its turn ended on a plan's limit (Claude's 5-hour or weekly, ChatGPT's, OpenRouter's
    /// credit): it waits for the reset, or another plan's model
    var blocked: Blocked? = nil

    var repo: String { (cwd as NSString).lastPathComponent }
    var name: String { title ?? prompt ?? repo }
    var busy: Bool { status != "idle" }
    /// Waiting on you: a permission prompt, or a question it ended its turn on.
    var needsYou: Bool { status == "waiting" || asks != nil }
    /// Its turn is over but it waits on tasks it left running (a CI wait, a monitor, an agent).
    var inBackground: Bool { status == "idle" && asks == nil && !(background ?? []).isEmpty }
}

/// Why a session is paused, and until when (agentd's blocked.go).
struct Blocked: Codable, Hashable {
    let kind: String // limit | credit
    let plan: String // claude | chatgpt | openrouter: whose limit
    var window: String? = nil // Claude's limit that's used up: "5-hour", "Week", "Week · Fable"
    let message: String // "Claude's 5-hour limit"
    var model: String? = nil // the model that was refused
    let at: Int
    /// When it can go on (unix seconds); nil when nobody says (ChatGPT, OpenRouter's credit)
    var resetsAt: Int? = nil
    let autoResume: Bool

    var resets: Date? { resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    /// Nothing gets through yet: the reply box stays locked until the reset, or until another
    /// plan's model takes over. With no reset known, only that (or Retry) unlocks it.
    func locked(at now: Date = .now) -> Bool { resets.map { $0 > now } ?? true }
}

/// A session from the transcripts, running or closed (GET /history).
struct Past: Codable, Hashable, Identifiable {
    let id: String
    let cwd: String
    let title: String
    let updated: Int
    let messages: Int
    let running: Bool

    var repo: String { (cwd as NSString).lastPathComponent }
}

/// One answer to a permission prompt (allow, always allow, reject...).
struct Choice: Codable, Hashable, Identifiable {
    let id: String
    let name: String
}

/// Tap-to-answer choices for a session's last message (GET /sessions/<id>/asks).
struct Asks: Codable, Hashable {
    struct Question: Codable, Hashable {
        let question: String
        let options: [String]
        let multi: Bool
        /// The line of the message's text that asks it (from 1): its choices go right under
        /// that paragraph. nil or 0: after the message (and from an older agentd)
        var line: Int? = nil
        /// Only an offer made in passing: it has choices, but the session doesn't need you for it
        var optional: Bool? = nil
    }

    let message: String // the message they answer; "" when it asks nothing
    let questions: [Question]

    /// Where a question is asked is marked in the message's text itself, so the Markdown is
    /// parsed once, as written: question i's mark is this private-use character plus i, at
    /// the end of its line. MarkdownBlocks takes the marks out and puts `.ask(i)` after the
    /// paragraph each was in.
    static let mark: UInt32 = 0xE000
    static let marks = 64

    static func index(of scalar: Unicode.Scalar) -> Int? {
        scalar.value >= mark && scalar.value < mark + UInt32(marks) ? Int(scalar.value - mark) : nil
    }

    func marked(_ text: String) -> String {
        // Lines as agentd counts them: split at every "\n"
        var lines = text.components(separatedBy: "\n")
        for (i, q) in questions.enumerated().prefix(Self.marks) {
            guard let n = q.line, n >= 1, n <= lines.count, let scalar = Unicode.Scalar(Self.mark + UInt32(i)) else { continue }
            lines[n - 1].unicodeScalars.append(scalar)
        }
        return lines.joined(separator: "\n")
    }
}

/// A model a new session can start on (GET /models).
struct Model: Codable, Hashable, Identifiable {
    let value: String // default, opus, fable, sonnet, haiku, or a full id
    let name: String
    let description: String
    var id: String { value }
    /// The current models go first; the rest are older versions.
    var isAlias: Bool { !value.hasPrefix("claude-") }
}

/// Every model a session can run, with public benchmark scores (GET /catalog).
struct Catalog: Codable, Hashable {
    /// A score to rank and compare by.
    struct Bench: Codable, Hashable, Identifiable {
        let key, name, detail, source, url, unit: String
        var id: String { key }
    }

    struct Entry: Codable, Hashable, Identifiable {
        let id: String   // what the session runs: claude-opus-5-5, openrouter/z-ai/glm-5.4
        let name: String // GLM 5.4
        let lab: String
        let site: String?
        let released: Double
        let context: Int
        let priceIn: Double  // $ per million tokens
        let priceOut: Double
        let plan: String     // claude or chatgpt (your plans) | openrouter (its credit)
        let open: Bool?
        let scores: [String: Double]
        let variants: [String: String]?

        enum CodingKeys: String, CodingKey {
            case id, name, lab, site, released, context, plan, open, scores, variants
            case priceIn = "in", priceOut = "out"
        }

        var releasedAt: Date { Date(timeIntervalSince1970: released) }
        var isNew: Bool { releasedAt > .now.addingTimeInterval(-14 * 86400) }
        var onPlan: Bool { plan != "openrouter" }
        /// Who pays: "Claude plan", "ChatGPT plan" or "OpenRouter credit"
        var payer: String { plan == "claude" ? "Claude plan" : plan == "chatgpt" ? "ChatGPT plan" : "OpenRouter credit" }
    }

    let models: [Entry]
    let benches: [Bench]
    let alerts: [String]?
    let updated: Double
}

/// A machine's ChatGPT sign-in (GET /chatgpt): its models run on your ChatGPT plan.
struct ChatGPTStatus: Codable, Hashable {
    struct Model: Codable, Hashable {
        let slug, name: String
    }
    let signedIn: Bool
    let email: String?
    let models: [Model]
    /// The app registration and identity the other machines sign in with
    let clientID: String?
    let idToken: String?
}

/// A machine's Claude usage (GET /usage): its account's plan limits, and its own tokens.
struct Usage: Codable, Hashable {
    struct Limit: Codable, Hashable {
        let label: String    // "5-hour", "Week", "Week · Fable"
        let percent: Double  // used
        let severity: String // normal | warning | critical
        let resetsAt: String // ISO 8601
        var resets: Date? { Usage.date(resetsAt) }
    }
    struct Day: Codable, Hashable { let date: String; let tokens: Int }
    struct Count: Codable, Hashable { let name: String; let tokens: Int }

    let account: String
    let email: String
    let limits: [Limit]
    let limitsAt: String
    let days: [Day]
    let models: [Count]
    let projects: [Count]
    /// ChatGPT and OpenRouter usage. Missing from an older agentd.
    var plans: [Plan]? = nil

    struct Plan: Codable, Hashable {
        let plan: String       // chatgpt | openrouter
        let name: String
        let tokens: Int        // last 7 days (UTC), this machine's sessions
        var today: Int? = nil  // today's tokens (UTC); missing from older agentd
        var limited: String? = nil  // ChatGPT: a request hit a usage limit at this time (ISO 8601)
        var balance: Double? = nil  // OpenRouter: dollars left
        var credits: Double? = nil  // OpenRouter: dollars bought
        var spent: Double? = nil    // OpenRouter: dollars this week
        let manage: String     // where to see or change it

        var limitedSince: Date? { limited.flatMap(Usage.date) }
        /// OpenRouter credit nearly gone: under a fifth of what was bought, or under $2
        var low: Bool {
            guard let balance else { return false }
            return balance < 2 || balance < (credits ?? 0) / 5
        }
        /// What needs you, in a few words ("ChatGPT limit", "OpenRouter $1.20"), else nil
        var alert: String? {
            if limitedSince != nil { return "\(name) limit" }
            if low, let balance { return "\(name) \(balance.formatted(.currency(code: "USD")))" }
            return nil
        }
    }

    var fetched: Date? { Usage.date(limitsAt) }
    var today: Int { days.last?.tokens ?? 0 }
    var week: Int { days.reduce(0) { $0 + $1.tokens } }

    /// Made once: views ask for dates on every redraw
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let whole = ISO8601DateFormatter()

    static func date(_ s: String) -> Date? { fractional.date(from: s) ?? whole.date(from: s) }
}

/// How busy a machine is right now, in whole percent (agentd's "load" events, sent when it
/// has moved a few points).
struct Load: Codable, Hashable {
    struct GPU: Codable, Hashable {
        let util: Int
        let mem: Int
    }
    let cpu: Int
    let mem: Int
    let disk: Int // the filesystem holding ~
    let gpus: [GPU]
}

/// A machine's hardware (GET /info); ec2 when it's an EC2 instance.
/// What's off on a machine and how to turn it on (GET /setup).
struct MachineSetup: Codable, Hashable {
    struct Suggestion: Codable, Hashable, Identifiable {
        let id: String
        let title: String
        let detail: String
        let fix: String // a command to run on the machine, "" when it's more than one
    }
    let features: [String: Bool]
    let suggestions: [Suggestion]
}

struct MachineInfo: Codable, Hashable {
    struct GPU: Codable, Hashable {
        let name: String
        let mem: Double // GiB
    }

    struct EC2: Codable, Hashable {
        let id, type, region, zone: String
        let price: Double // USD/hour on demand; 0 if unknown
        let launched: String
    }

    let cpus: Int
    let cpuModel: String
    let mem: Double // GiB
    let gpus: [GPU]
    let disk: Double // GiB
    let diskFree: Double
    let os: String
    let kernel: String
    let arch: String
    let uptime: Int // seconds, when fetched
    let ec2: EC2?
    var ip: String? = nil // its public address (newer agentd)

    /// "32 CPU · 121 GB · 1× RTX PRO 4500"
    var summary: String {
        var parts = ["\(cpus) CPU", "\(Int(mem.rounded())) GB"]
        var counts: [(String, Int)] = []
        for g in gpus.map({ Self.short($0.name) }) {
            if let i = counts.firstIndex(where: { $0.0 == g }) { counts[i].1 += 1 } else { counts.append((g, 1)) }
        }
        parts += counts.map { "\($0.1)× \($0.0)" }
        return parts.joined(separator: " · ")
    }

    /// A GPU's model without the vendor and the marketing: "NVIDIA RTX PRO 4500 Blackwell
    /// Server Edition" is "RTX PRO 4500", "NVIDIA H100 80GB HBM3" is "H100".
    static func short(_ name: String) -> String {
        let noise: Set<String> = ["NVIDIA", "Tesla", "Blackwell", "Hopper", "Ada", "Ampere", "Server", "Edition",
                                  "Generation", "Tensor", "Core", "GPU", "PCIe", "SXM", "SXM4", "SXM5", "NVL"]
        let words = name.split(separator: " ").map(String.init).filter { w in
            !noise.contains(w) && w.range(of: #"^(\d+GB|HBM\d*e?|-.*)$"#, options: .regularExpression) == nil
        }
        return words.isEmpty ? name : words.joined(separator: " ")
    }
}

/// A published build (GET /releases): tag v1.0.<build>, notes in Markdown.
struct Release: Codable, Hashable, Identifiable {
    let tag: String
    let build: Int
    let name: String
    let notes: String
    let date: String
    var id: String { tag }
}

struct Todo: Codable, Hashable {
    let text: String
    let status: String // pending | in_progress | completed
}

struct Window: Codable, Hashable {
    let target, session, name, path, command: String
}

struct HostState: Codable, Hashable {
    let host: String
    let sessions: [Agent]
    let windows: [Window]
    let repos: [String]
    var ops: [Op]? = nil // spawns, terminations, updates and publishes this machine is running or ran
    var config: ConfigStatus? = nil // its dotfiles against origin (nil: agentd predates it)
    var clones: [Clone]? = nil // repos it's cloning, or failed to
}

/// A machine's dotfiles against origin: commits to pull (behind), commits and files not
/// pushed (ahead, changed), and a pull ./update hasn't applied yet (unapplied).
struct ConfigStatus: Codable, Hashable {
    let behind: Int
    let ahead: Int
    let changed: Int
    let unapplied: Bool

    /// Update would bring something in.
    var incoming: Bool { behind > 0 || unapplied }
    /// It has changes of its own that aren't on origin.
    var outgoing: Bool { ahead > 0 || changed > 0 }

    /// A small glyph for the machine's pill; nil when in sync.
    var symbol: String? {
        switch (incoming, outgoing) {
        case (true, true): "arrow.up.arrow.down.circle"
        case (true, false): "arrow.down.circle"
        case (false, true): "arrow.up.circle"
        case (false, false): nil
        }
    }

    /// What's out of sync: "3 commits to pull · 2 uncommitted files"; "Up to date" when nothing is.
    var detail: String {
        func n(_ count: Int, _ what: String) -> String { "\(count) \(what)\(count == 1 ? "" : "s")" }
        var parts: [String] = []
        if behind > 0 { parts.append(n(behind, "commit") + " to pull") }
        if unapplied { parts.append("pulled, not applied") }
        if ahead > 0 { parts.append(n(ahead, "commit") + " to push") }
        if changed > 0 { parts.append(n(changed, "uncommitted file")) }
        return parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }

    /// The same as a heading: "Config: 3 commits to pull".
    var summary: String { incoming || outgoing ? "Config: " + detail : "Config up to date" }
}

/// A repo a machine is cloning (HostState.clones); once done it's in repos instead.
struct Clone: Codable, Hashable {
    let repo: String // owner/name
    let path: String
    var error: String? = nil
}

/// A GitHub repo the account can clone (GET /github-repos).
struct GithubRepo: Codable, Hashable, Identifiable {
    let name: String // owner/name
    let description: String
    let `private`: Bool
    let pushed: Int
    let path: String // where it clones to: ~/code/name for your own, else ~/code/owner/name
    var id: String { name }
    /// Its path under ~/code, the same on every machine.
    var relative: String { codeRelative(path) }
}

/// A path under ~/code without the machine's home: "cedana/cedana".
func codeRelative(_ path: String) -> String {
    path.replacingOccurrences(of: #"^.*/code/"#, with: "", options: .regularExpression)
}

/// A spawn, termination, update or publish, run by the agentd that reports it (HostState.ops).
struct Op: Codable, Hashable, Identifiable {
    let id: String
    let kind: String // spawn | terminate | update | image (publishing the dev images)
    let name: String
    let region: String
    let type: String
    let disk: Int
    let status: String // running | done | failed
    let steps: [String]
    let step: Int // the current step; steps.count once done
    let detail: String // the latest log line
    let error: String
    let started: Int
    let ended: Int
    let instance: String
    let ip: String
    var times: [Int]? = nil // when each step began, unix seconds; 0 if it hasn't (newer agentd)

    var running: Bool { status == "running" }

    /// How long a finished step took: until the next step that began, or the op's end.
    func took(_ i: Int) -> Int? {
        guard let times, i < times.count, times[i] > 0 else { return nil }
        let end = times[(i + 1)...].first { $0 > 0 } ?? (ended > 0 ? ended : nil)
        return end.map { $0 - times[i] }
    }
}

/// An EC2 instance type a machine can be spawned on (GET /instance-types).
struct InstanceType: Codable, Hashable, Identifiable {
    let type: String
    let category: String // cpu | gpu
    let vcpu: Int
    let mem: Double // GiB
    let gpus: Int
    let gpu: String
    let gpuMem: Double // GiB
    let arch: String
    let price: Double // USD/hr on demand; 0 if unknown
    var id: String { type }
}

/// A machine's EC2 instance (GET /instances): every instance tagged handy=<machine name>.
struct Instance: Codable, Hashable, Identifiable {
    let name: String
    let id: String
    let region: String
    let type: String
    let state: String
    let launched: String
}

struct Message: Codable, Hashable, Identifiable {
    let id: String
    let role: String // user | assistant | tool
    let text: String
    var at: Int? = nil // when it was written, unix seconds; a tool step: when it started (newer agentd)
    /// The thread it's in: yours, or Claude's answer or ask to it. nil for Claude's working
    /// notes and tools, and in a session without threads
    var thread: String? = nil
    var kind: String? = nil // answer | ask: Claude's, sent to a thread
    var questions: [Asks.Question]? = nil // an ask's
}

/// One thread of a session (GET /sessions/{id}/threads).
struct ThreadInfo: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let last: String // its newest message's id
    let text: String // and that message's first line
    let role: String // user | assistant
    var kind: String? = nil // answer | ask
    let updated: Int
    let count: Int
    var closed: Bool? = nil

    /// Claude asked you something there and you haven't replied
    var asking: Bool { role == "assistant" && kind == "ask" }
}

struct APIError: LocalizedError {
    let errorDescription: String?
}

/// A "messages" event: new messages to append, or (reset) the newest page to start over with.
struct MessagesEvent: Codable {
    let reset: Bool
    let messages: [Message]
}

/// One server-sent event from /events: "state" or "messages", with its JSON.
struct Event {
    let name: String
    let data: Data
}

struct API {
    let url: String
    init(host: Host) { url = host.url }
    init(url: String) { self.url = url }

    /// fresh: skip agentd's 30 s cache of the list (after a spawn or termination).
    func machines(fresh: Bool = false) async throws -> [Host] {
        try JSONDecoder().decode([Host].self, from: await call(fresh ? "/machines?fresh" : "/machines", timeout: 10))
    }

    func state() async throws -> HostState { try JSONDecoder().decode(HostState.self, from: await call("/state", timeout: 15)) }

    /// A page of messages: the newest, or the ones just before `before`.
    func messages(_ id: String, before: String? = nil, thread: String? = nil) async throws -> [Message] {
        var path = "/sessions/\(id)/messages?thread=\(thread ?? "")"
        if let before { path += "&before=\(before)" }
        return try JSONDecoder().decode([Message].self, from: await call(path, timeout: 15))
    }

    /// Returns whether agentd queued the reply until the current turn ends.
    func send(_ id: String, _ prompt: String, thread: String? = nil) async throws -> Bool {
        let data = try await call("/send", ["ID": id, "Prompt": prompt, "Thread": thread ?? ""], timeout: 20)
        return (try? JSONDecoder().decode([String: Bool].self, from: data))?["queued"] ?? false
    }

    /// Saves a photo (JPEG) on the machine; its path goes in the message for Claude to read.
    func upload(_ jpeg: Data) async throws -> String {
        var req = try request("/upload", timeout: 60)
        req.httpMethod = "POST"
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        let (data, resp) = try await URLSession.shared.upload(for: req, from: jpeg)
        try check(resp, data)
        guard let path = (try? JSONDecoder().decode([String: String].self, from: data))?["path"] else {
            throw APIError(errorDescription: "The machine didn't keep the photo")
        }
        return path
    }

    /// A photo /upload saved, by its file name.
    func photo(_ name: String) async throws -> Data { try await call("/uploads/\(name)", timeout: 30) }

    func retry(_ id: String, _ prompt: String) async throws { _ = try await call("/retry", ["ID": id, "Prompt": prompt]) }

    func unqueue(_ id: String, _ prompt: String) async throws { _ = try await call("/unqueue", ["ID": id, "Prompt": prompt]) }

    func stop(_ id: String) async throws { _ = try await call("/stop", ["ID": id]) }

    /// Ends a running session; replying later resumes it.
    func close(_ id: String) async throws { _ = try await call("/close", ["ID": id]) }

    /// Switches a running session to another model, from its next turn.
    func setModel(_ id: String, _ model: String) async throws { _ = try await call("/model", ["ID": id, "Model": model], timeout: 30) }
    /// How hard a session agentd runs thinks from its next request (low ... max), whatever the model.
    func setEffort(_ id: String, _ effort: String) async throws { _ = try await call("/effort", ["ID": id, "Effort": effort], timeout: 30) }
    /// Whether a blocked session continues by itself once its limit resets.
    func setAutoResume(_ id: String, _ on: Bool) async throws { _ = try await call("/autoresume", ["ID": id, "On": on ? "true" : "false"]) }

    /// Recent sessions, running or not: in one project, or everywhere.
    func history(cwd: String? = nil, limit: Int = 30) async throws -> [Past] {
        var path = "/history?limit=\(limit)"
        if let cwd, let q = cwd.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) { path += "&cwd=\(q)" }
        return try JSONDecoder().decode([Past].self, from: await call(path, timeout: 20))
    }

    /// Choices for the session's last message. The first ask for a message takes a few
    /// seconds (a small model reads it); after that it's instant.
    func threads(_ id: String) async throws -> [ThreadInfo] {
        try JSONDecoder().decode([ThreadInfo].self, from: await call("/sessions/\(id)/threads", timeout: 15))
    }

    /// Tucks a thread away (or brings it back). An answer to it brings it back too.
    func closeThread(_ id: String, _ thread: String, closed: Bool = true) async throws {
        _ = try await call("/sessions/\(id)/threads/\(thread)/close", ["Closed": closed ? "true" : "false"])
    }

    func asks(_ id: String) async throws -> Asks { try JSONDecoder().decode(Asks.self, from: await call("/sessions/\(id)/asks", timeout: 45)) }

    func permit(_ id: String, _ option: String) async throws { _ = try await call("/permit", ["ID": id, "Option": option]) }

    func models() async throws -> [Model] { try JSONDecoder().decode([Model].self, from: await call("/models", timeout: 15)) }

    func catalog() async throws -> Catalog { try JSONDecoder().decode(Catalog.self, from: await call("/catalog", timeout: 20)) }

    func dismissModel(_ id: String) async throws { _ = try await call("/catalog/dismiss", ["ID": id]) }

    func chatgpt() async throws -> ChatGPTStatus { try JSONDecoder().decode(ChatGPTStatus.self, from: await call("/chatgpt", timeout: 20)) }

    /// The ChatGPT sign-in page to open; it sends the browser back to 127.0.0.1:1455.
    /// With another machine's registration, it signs in without asking you to approve again.
    func chatgptLogin(_ with: ChatGPTStatus? = nil) async throws -> URL {
        var body: [String: String] = [:]
        if let with, let client = with.clientID {
            body = ["ClientID": client, "IDToken": with.idToken ?? "", "Email": with.email ?? ""]
        }
        let d = try JSONDecoder().decode([String: String].self, from: await call("/chatgpt/login", body, timeout: 20))
        guard let u = d["url"].flatMap(URL.init(string:)) else { throw APIError(errorDescription: "agentd gave no sign-in page") }
        return u
    }

    func chatgptCallback(_ url: URL) async throws -> ChatGPTStatus {
        try JSONDecoder().decode(ChatGPTStatus.self, from: await call("/chatgpt/callback", ["URL": url.absoluteString], timeout: 30))
    }

    func chatgptLogout() async throws -> ChatGPTStatus {
        try JSONDecoder().decode(ChatGPTStatus.self, from: await call("/chatgpt/logout", [:], timeout: 30))
    }

    func usage() async throws -> Usage { try JSONDecoder().decode(Usage.self, from: await call("/usage", timeout: 20)) }

    func releases() async throws -> [Release] { try JSONDecoder().decode([Release].self, from: await call("/releases", timeout: 20)) }

    /// Starts a session and returns its id, or nil if Claude was slow to start (or agentd predates ids).
    /// Opening nvim and Claude can take most of a minute.
    func start(repo: String, prompt: String, model: String = "default", thread: String? = nil) async throws -> String? {
        let data = try await call("/new", ["Repo": repo, "Prompt": prompt, "Model": model, "Thread": thread ?? ""], timeout: 90)
        let id = (try? JSONDecoder().decode([String: String].self, from: data))?["id"] ?? ""
        return id.isEmpty ? nil : id
    }

    func regions() async throws -> [String] { try JSONDecoder().decode([String].self, from: await call("/regions", timeout: 20)) }

    func instanceTypes(region: String) async throws -> [InstanceType] {
        try JSONDecoder().decode([InstanceType].self, from: await call("/instance-types?region=\(region)", timeout: 60))
    }

    func instances() async throws -> [Instance] { try JSONDecoder().decode([Instance].self, from: await call("/instances", timeout: 60)) }

    /// Starts spawning a machine (this one runs it) and returns the op's id.
    func spawn(name: String, region: String, type: String, disk: Int) async throws -> String {
        let data = try await call("/spawn", ["Name": name, "Region": region, "Type": type, "Disk": String(disk)], timeout: 30)
        return try JSONDecoder().decode([String: String].self, from: data)["id"] ?? ""
    }

    /// Starts terminating another machine (never the one called) and returns the op's id.
    func terminate(name: String) async throws -> String {
        let data = try await call("/terminate", ["Name": name], timeout: 30)
        return try JSONDecoder().decode([String: String].self, from: data)["id"] ?? ""
    }

    /// Updates the machine called (kind "machine": its ./update pulls the dotfiles, reinstalls
    /// and restarts agentd) or publishes the dev images from it (kind "image": its ./publish).
    /// Returns the op's id.
    func update(kind: String) async throws -> String {
        let data = try await call("/update", ["Kind": kind], timeout: 30)
        return try JSONDecoder().decode([String: String].self, from: data)["id"] ?? ""
    }

    /// Every repo the machine's gh can clone, newest push first.
    func githubRepos() async throws -> [GithubRepo] {
        try JSONDecoder().decode([GithubRepo].self, from: await call("/github-repos", timeout: 60))
    }

    /// Starts cloning owner/name into ~/code; progress is in the state's clones.
    func clone(_ repo: String) async throws { _ = try await call("/clone", ["Repo": repo], timeout: 30) }

    func dismiss(op id: String) async throws { _ = try await call("/dismiss", ["ID": id]) }

    func setup() async throws -> MachineSetup { try JSONDecoder().decode(MachineSetup.self, from: await call("/setup", timeout: 20)) }

    func info() async throws -> MachineInfo { try JSONDecoder().decode(MachineInfo.self, from: await call("/info", timeout: 20)) }

    /// What a link points at (a PR, ticket, run…) and its status, read on the machine.
    func link(_ url: URL) async throws -> LinkInfo {
        let q = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return try JSONDecoder().decode(LinkInfo.self, from: await call("/link?url=\(q)", timeout: 25))
    }

    /// A site's icon, fetched by the machine: the phone never contacts the site.
    func favicon(_ host: String) async throws -> Data {
        let q = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: ".-"))) ?? ""
        return try await call("/favicon?host=\(q)", timeout: 20)
    }

    /// Times a GET /ping: the round trip in milliseconds, and the Cloudflare edge it went
    /// through (the end of cf-ray, e.g. "IAD").
    func ping() async throws -> (ms: Double, edge: String?) {
        let req = try request("/ping", timeout: 10)
        let start = ContinuousClock.now
        let (_, resp) = try await URLSession.shared.data(for: req)
        let elapsed = ContinuousClock.now - start
        guard let http = resp as? HTTPURLResponse, http.statusCode == 204 else { throw APIError(errorDescription: "no ping") }
        let edge = (http.value(forHTTPHeaderField: "cf-ray")?.split(separator: "-").last).map(String.init)
        return (Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000, edge)
    }

    /// You read a session up to a message: it leaves the Live Activity.
    func seen(_ session: String, upTo message: String) async throws {
        _ = try await call("/seen", ["Session": session, "Message": message])
    }

    func registerPush(kind: String, token: String, label: String, device: String = "") async throws {
        _ = try await call("/push", ["Kind": kind, "Token": token, "Label": label, "Device": device, "Proof": await Config.proof ?? ""])
    }

    /// Streams /events until the connection drops. agentd sends a comment every 15s, so a
    /// 30s silence means the stream is dead. With a session, "messages" events carry only
    /// what came after `after` (see MessagesEvent).
    func events(session: String? = nil, after: String? = nil, thread: String? = nil) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var path = "/events"
                    if let session { path += "?session=\(session)&after=\(after ?? "")&thread=\(thread ?? "")" }
                    let (bytes, resp) = try await URLSession.shared.bytes(for: request(path, timeout: 30))
                    try check(resp, nil)
                    var name = "message"
                    // .lines skips the blank line that ends an event; agentd's data is one line.
                    for try await line in bytes.lines {
                        if let v = line.dropPrefix("event: ") {
                            name = v
                        } else if let v = line.dropPrefix("data: ") {
                            continuation.yield(Event(name: name, data: Data(v.utf8)))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func request(_ path: String, _ body: [String: String]? = nil, timeout: TimeInterval) throws -> URLRequest {
        guard let u = URL(string: url + path), let token = Config.token(for: u) else { throw APIError(errorDescription: "Not one of your machines: \(url)") }
        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        req.setValue("Handy/\(build) (\(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") \(Bundle.main.bundleURL.pathExtension), \(Config.persisted ? "keychain" : "no keychain"))", forHTTPHeaderField: "User-Agent")
        if let body {
            req.httpMethod = "POST"
            req.httpBody = try JSONEncoder().encode(body)
        }
        return req
    }

    private func check(_ resp: URLResponse, _ data: Data?) throws {
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            throw APIError(errorDescription: text.isEmpty ? "HTTP \(http.statusCode)" : text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    // /new waits for nvim and avante to start, hence the long default
    private func call(_ path: String, _ body: [String: String]? = nil, timeout: TimeInterval = 60) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: request(path, body, timeout: timeout))
        try check(resp, data)
        return data
    }
}

private extension String {
    func dropPrefix(_ p: String) -> String? { hasPrefix(p) ? String(dropFirst(p.count)) : nil }
}

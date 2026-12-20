import Foundation
import SwiftUI

/// Sample data for CI screenshots: launch with `-demo list|chat|busy|background|first|reply|new`
/// (first: a chat just started, only your prompt so far; reply: then a short reply you haven't seen;
/// new: New session on two machines, one cloning). Never touches the network.
enum Demo {
    static var screen: String? { UserDefaults.standard.string(forKey: "demo") }
    /// Which scripted motion a slow demo plays (`-demo slow -script fold`); none: a send.
    static var script: String? { UserDefaults.standard.string(forKey: "script") }

    static let host = Host(name: "us-east-1", url: "https://demo.invalid", online: true)

    static let info = MachineInfo(cpus: 32, cpuModel: "Intel(R) Xeon(R) 6975P-C", mem: 120.8,
                                  gpus: [.init(name: "NVIDIA RTX PRO 4500 Blackwell Server Edition", mem: 31.86)],
                                  disk: 1982.8, diskFree: 1817.6, os: "Ubuntu 24.04.5 LTS", kernel: "7.0.0-1014-aws",
                                  arch: "amd64", uptime: 129_795,
                                  ec2: .init(id: "i-0f0d1533c3f74048c", type: "g7.8xlarge", region: "us-east-1", zone: "us-east-1c",
                                             price: 4.08624, launched: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-37 * 3600))))

    /// Busy CPU, a GPU nearly full, memory fine, disk low: every colour of the bars.
    static let load = Load(cpu: 72, mem: 38, disk: 9, gpus: [.init(util: 94, mem: 61)])

    static func agent(busy: Bool, last: String = "m6") -> Agent {
        var a = Agent(id: "s1", cwd: "/home/me/code/handy", target: "main:1.0", title: "Fix flaky reconnect test",
              attach: "tmux attach -t %1", status: busy ? "working" : "idle", prompt: nil,
              activity: busy ? "Running the test suite" : nil, done: busy ? 2 : 4, total: 4,
              queued: nil, failed: nil, last: last,
              todos: [
                  Todo(text: "Reproduce the flake", status: "completed"),
                  Todo(text: "Find the race", status: "completed"),
                  Todo(text: busy ? "Running the test suite" : "Run the suite", status: busy ? "in_progress" : "completed"),
                  Todo(text: "Write it up", status: busy ? "pending" : "completed"),
              ],
              updated: Int(Date().timeIntervalSince1970) - 90, frontend: "handy", model: "Fable 5.2")
        // Stacks in the rail and the row: Linear (two), a GitHub PR and run
        a.links = ["https://linear.app/acme/issue/ENG-42", "https://linear.app/acme/issue/ENG-17",
                   "https://github.com/acme/api/pull/12", "https://github.com/acme/api/actions/runs/1234567890"]
        return a
    }

    /// Claude's 5-hour limit stopped it: it goes on by itself in 1h 12m
    static var paused: Blocked {
        let now = Int(Date().timeIntervalSince1970)
        return Blocked(kind: "limit", plan: "claude", window: "5-hour", message: "Claude's 5-hour limit",
                       model: "claude-fable-5-2", at: now - 600, resetsAt: now + 4320, autoResume: true)
    }

    /// `-demo blocked`: the limit's error, as Claude Code ends the turn with it.
    static let limitError = Message(id: "e1", role: "error", text: "API Error: Server is temporarily limiting requests (not your usage limit) · litellm.RateLimitError: AnthropicException - {\"type\":\"error\"}")

    /// `-demo blocked`: the models to go on with now.
    static let catalog = Catalog(models: [
        .init(id: "claude-fable-5-2", name: "Claude Fable 5.2", lab: "Anthropic", site: nil, released: 1794253781, context: 1_000_000,
              priceIn: 8, priceOut: 40, plan: "claude", open: nil, scores: ["intelligence": 65], variants: nil),
        .init(id: "chatgpt/gpt-6.3-astra", name: "GPT-6.3 Astra", lab: "OpenAI", site: nil, released: 1796996550, context: 1_050_000,
              priceIn: 8, priceOut: 40, plan: "chatgpt", open: nil, scores: ["intelligence": 64], variants: nil),
        .init(id: "openrouter/google/gemini-4-neon", name: "Gemini 4 Neon", lab: "Google", site: nil, released: 1795006977, context: 1_048_576,
              priceIn: 3, priceOut: 15, plan: "openrouter", open: nil, scores: ["intelligence": 62], variants: nil),
        .init(id: "openrouter/google/gemini-4-carbon", name: "Gemini 4 Carbon", lab: "Google", site: nil, released: 1794326871, context: 1_048_576,
              priceIn: 4, priceOut: 20, plan: "openrouter", open: nil, scores: ["intelligence": 60], variants: nil),
    ], benches: [], alerts: nil, updated: Date().timeIntervalSince1970)

    static func state(busy: Bool, last: String = "m6", background: Bool = false, blocked: Bool = false) -> HostState {
        let other = Agent(id: "s2", cwd: "/home/me/code/dotfiles", target: "dots:2.0", title: "Tidy tmux config",
                          attach: nil, status: "waiting", prompt: nil, activity: "Allow Bash: git push?",
                          done: 0, total: 0, queued: nil, failed: nil, last: "x9", todos: nil,
                          updated: Int(Date().timeIntervalSince1970) - 600, frontend: "terminal")
        // Its turn ended on a question for you
        var asking = Agent(id: "s3", cwd: "/home/me/code/handy", target: "main:2.0", title: "Usage chart style",
                           attach: nil, status: "idle", prompt: nil, activity: nil,
                           done: 0, total: 0, queued: nil, failed: nil, last: "y2", todos: nil,
                           updated: Int(Date().timeIntervalSince1970) - 1200, frontend: "handy")
        asking.asks = "Bars or lines for daily usage?"
        // Its turn is over, but it waits on CI it left running
        var waitingOnCI = Agent(id: "s4", cwd: "/home/me/code/handy", target: "main:3.0", title: "Live Activity redesign",
                                attach: nil, status: "idle", prompt: nil, activity: nil,
                                done: 0, total: 0, queued: nil, failed: nil, last: "z1", todos: nil,
                                updated: Int(Date().timeIntervalSince1970) - 300, frontend: "terminal")
        waitingOnCI.background = ["Wait for CI build and screens job"]
        var lead = agent(busy: busy, last: blocked ? limitError.id : last)
        if background { lead.background = ["Wait for CI build and screens job", "Watch the deploy"] }
        if blocked { lead.blocked = paused }
        // Claude's limit stopped it: paused, counting down to the reset
        var limited = Agent(id: "s5", cwd: "/home/me/code/acme/api", target: nil, title: "Checkout redesign",
                            attach: nil, status: "idle", prompt: nil, activity: nil,
                            done: 3, total: 7, queued: nil, failed: nil, last: "w1", todos: nil,
                            updated: Int(Date().timeIntervalSince1970) - 900, frontend: "handy", model: "Opus 5.5")
        limited.blocked = paused
        // Behind origin, with a change of its own: the pill's config glyph
        return HostState(host: "us-east-1", sessions: [lead, other, waitingOnCI, asking, limited], windows: [],
                         repos: ["/home/me/code/handy", "/home/me/code/dotfiles", "/home/me/code/acme/api"],
                         config: ConfigStatus(behind: 3, ahead: 0, changed: 2, unapplied: false))
    }

    /// `-demo new`: a second machine, in sync, with a project of its own.
    static let host2 = Host(name: "gpu-box", url: "https://demo2.invalid", online: true)
    static let state2 = HostState(host: "gpu-box", sessions: [], windows: [],
                                  repos: ["/home/me/code/dotfiles", "/home/me/code/acme/web"],
                                  config: ConfigStatus(behind: 0, ahead: 0, changed: 0, unapplied: false))

    /// `-demo new`: GitHub repos to clone, newest push first.
    static let github: [GithubRepo] = [
        .init(name: "me/handy", description: "Your coding agents on iPhone and iPad", private: true, pushed: 1_764_960_000, path: "/home/me/code/handy"),
        .init(name: "acme/api", description: "Payments API", private: false, pushed: 1_764_950_000, path: "/home/me/code/acme/api"),
        .init(name: "acme/web", description: "Storefront web app", private: true, pushed: 1_764_940_000, path: "/home/me/code/acme/web"),
        .init(name: "acme/infra", description: "Terraform for production", private: true, pushed: 1_764_930_000, path: "/home/me/code/acme/infra"),
        .init(name: "acme/ml", description: "Model training jobs", private: false, pushed: 1_764_920_000, path: "/home/me/code/acme/ml"),
        .init(name: "AdventOfVim/GS1", description: "", private: false, pushed: 1_764_910_000, path: "/home/me/code/AdventOfVim/GS1"),
    ]

    /// `-demo older`: a long chat, its newest page loaded and the rest a page at a time
    static let older: [Message] = (0..<320).map { i in
        switch i % 4 {
        case 0: Message(id: "o\(i)", role: "user", text: "Question \(i / 4): can you check the **reconnect** path again?")
        case 1, 2: Message(id: "o\(i)", role: "tool", text: "Bash: Run step \(i)")
        default: Message(id: "o\(i)", role: "assistant", text: String(repeating: "Reply \(i): the run passed and the race is gone. ", count: 1 + i % 5))
        }
    }

    /// `-demo steps`: a long busy session whose newest page is nearly all steps (77 of 80, as
    /// in a real one that flickered), so that page alone is about a screen tall
    static let steps: [Message] = (0..<400).map { i in
        if i >= 320 { // the newest page: three short replies among the steps
            return [330, 395, 399].contains(i) ? Message(id: "t\(i)", role: "assistant", text: "Step \(i): the suite passed and vet is clean.")
                : Message(id: "t\(i)", role: "tool", text: "Bash: Run step \(i)")
        }
        return i % 5 == 0 ? Message(id: "t\(i)", role: "assistant", text: String(repeating: "Reply \(i): the run passed. ", count: 1 + i % 7))
            : Message(id: "t\(i)", role: "tool", text: "Bash: Run step \(i)")
    }

    static let messages: [Message] = [
        Message(id: "m1", role: "user", text: "The **reconnect** test flakes about 1 in 5 runs. Can you find out why?\n\n/home/ubuntu/.local/state/agentd/uploads/photo-demo-1.jpg\n/home/ubuntu/.local/state/agentd/uploads/photo-demo-2.jpg"),
        Message(id: "t1", role: "tool", text: "Bash: Run the test 20 times"),
        Message(id: "t2", role: "tool", text: "Read: Store.swift"),
        Message(id: "t3", role: "tool", text: "Grep: lastEvent"),
        Message(id: "m2", role: "assistant", text: """
            ## Found it

            The stream task and the stale check both write `lastEvent`, and the check can run
            **between** the drop and the reconnect:

            1. The stream drops and is marked lost
            2. `checkStale()` sees an old timestamp
            3. The host flashes *not responding* for one tick

            ```swift
            if connected.remove(host.name) != nil {
                lastEvent[host.name] = Date() // grace runs from the drop
            }
            ```

            | Runs | Before | After |
            | --- | --- | --- |
            | 100 | 21 failed | 0 failed |

            Background: [URLSession and background tasks](https://developer.apple.com/documentation/foundation/urlsession).
            """),
        Message(id: "m3", role: "user", text: "Nice. While you're there:\n- check the `seen` endpoint\n- **don't** touch the push code\n\nThen deploy"),
        Message(id: "t4", role: "tool", text: "Edit: live.go"),
        Message(id: "m6", role: "assistant", text: "Done: `/seen` now ends the Live Activity right away.\n\n- Added a test\n- Deployed to **us-east-1**"),
    ]

    /// `-demo asks`: Claude's last message asks three things; each has its choices under it.
    static let question = Message(id: "q1", role: "assistant", text: """
        Both runs pass now. Before I wrap up:

        1. **Push:** OK to push the fix to `main`?
        2. **Changelog:** should I add an entry, and where?
        3. **Follow-ups:** want any of these while I'm here: a regression test, the same fix in `beam`, or a note in the README?
        """)
    static let asks = Asks(message: "q1", questions: [
        .init(question: "Push the fix to main?", options: ["Yes, push it", "No, open a PR"], multi: false, line: 3),
        .init(question: "Changelog entry?", options: ["Add under Fixed", "Add under Unreleased", "Skip it"], multi: false, line: 4),
        .init(question: "Follow-ups", options: ["Regression test", "Same fix in beam", "README note"], multi: true, line: 5, optional: true),
    ])

    /// Usage for the list screen's card.
    static let usage = Usage(
        account: "a1", email: "me@example.com",
        limits: [
            .init(label: "5-hour", percent: 38, severity: "normal", resetsAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(2 * 3600 + 600))),
            .init(label: "Week", percent: 61, severity: "normal", resetsAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 86400))),
            .init(label: "Week · Fable", percent: 82, severity: "warning", resetsAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 86400))),
        ],
        limitsAt: ISO8601DateFormatter().string(from: Date()),
        days: [0.4, 0, 2.0, 2.2, 0.8, 2.9, 2.7].enumerated().map { i, m in
            .init(date: String(Date.now.addingTimeInterval(Double(i - 6) * 86400).ISO8601Format().prefix(10)), tokens: Int(m * 1_000_000))
        },
        models: [.init(name: "Opus 5.5", tokens: 9_400_000), .init(name: "Fable 5.2", tokens: 1_600_000)],
        projects: [.init(name: "handy", tokens: 5_200_000), .init(name: "dotfiles", tokens: 4_900_000), .init(name: "api", tokens: 900_000)],
        plans: [.init(plan: "chatgpt", name: "ChatGPT", tokens: 2_100_000, today: 340_000, manage: "https://chatgpt.com/settings/usage"),
                .init(plan: "openrouter", name: "OpenRouter", tokens: 19_600, balance: 8.42, credits: 10, spent: 1.58,
                      manage: "https://openrouter.ai/settings/credits")])

    /// A busy machine's Live Activity content, for `-demo activity`: three sessions, so
    /// there's room for steps under them.
    static let activity = AgentsAttributes.ContentState(
        working: 2, waiting: 1, finished: 0, title: "Fix flaky reconnect test", step: "Running the test suite",
        done: 2, total: 5, queued: 3, background: 1,
        sessions: [
            .init(title: "Tidy tmux config", status: "waiting", step: "Allow Bash: git push?", done: 0, total: 0, queued: 0, steps: nil),
            .init(title: "Fix flaky reconnect test", status: "working", step: "Running the test suite", done: 2, total: 5, queued: 2,
                  steps: ["Edit: Store.swift", "Bash: Run the test 20 times"]),
            .init(title: "Handy header blur", status: "working", step: "Edit: ChatView.swift", done: 3, total: 4, queued: 1,
                  steps: ["Read: ChatView.swift", "Edit: ChatView.swift"]),
            .init(title: "Live Activity redesign", status: "background", step: "Wait for CI build and screens job", done: 0, total: 0, queued: 0,
                  steps: ["Wait for CI build and screens job"]),
        ])

    /// `-demo activityfull`: more sessions than fit; as many titles as fit, then steps.
    static let activityFull = AgentsAttributes.ContentState(
        working: 4, waiting: 1, finished: 1, title: "Fix flaky reconnect test", step: "Running the test suite",
        done: 2, total: 5, queued: 3, background: 1,
        sessions: activity.sessions! + [
            .init(title: "Usage chart style", status: "working", step: "Grep: chart", done: 0, total: 0, queued: 0, steps: ["Grep: chart"]),
            .init(title: "Agentd steps for every session", status: "working", step: "Bash: go test", done: 1, total: 3, queued: 0,
                  steps: ["Bash: go test"]),
            .init(title: "Release notes", status: "done", step: "", done: 3, total: 3, queued: 0, steps: ["Edit: RELEASE_NOTES.md"]),
        ])
}

extension Demo {
    /// One session alone that needs you, for `-demo needsyou`: what it asks shows.
    static let activityNeedsYou = AgentsAttributes.ContentState(
        working: 0, waiting: 1, finished: 0, title: "Usage chart style", step: "Bars or lines for daily usage?",
        done: 0, total: 0, queued: 0,
        sessions: [.init(title: "Usage chart style", status: "waiting", step: "Bars or lines for daily usage?", done: 0, total: 0, queued: 0, steps: nil)])

    /// One session alone, for `-demo solo`: its steps show.
    static let activitySolo = AgentsAttributes.ContentState(
        working: 1, waiting: 0, finished: 0, title: "Fix flaky reconnect test", step: "Running the test suite",
        done: 2, total: 5, queued: 1,
        sessions: [.init(title: "Fix flaky reconnect test", status: "working", step: "Running the test suite", done: 2, total: 5, queued: 1,
                         steps: ["Read: StoreTests.swift", "Edit: Store.swift", "Grep: lastEvent", "Bash: Run the test 20 times"])])
}

/// `-demo activity`: the Live Activity as the lock screen shows it (CI can't screenshot the
/// real lock screen), on a stand-in wallpaper and the system's see-through material.
struct ActivityDemo: View {
    var state = Demo.activity

    var body: some View {
        ZStack {
            LinearGradient(colors: [.indigo, .teal, .orange], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack {
                Spacer()
                LockScreenView(host: "us-east-1", state: state)
                    .padding(16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .padding(.horizontal, 12)
                Spacer().frame(height: 120)
            }
        }
    }
}

/// `-demo widget`: the lock-screen usage widget, at its real size on a stand-in wallpaper.
struct UsageWidgetDemo: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [.indigo, .teal, .orange], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack(spacing: 12) {
                Text("9:41").font(.system(size: 96, weight: .semibold)).foregroundStyle(.white)
                HStack(spacing: 12) {
                    UsageWidgetView(limits: Demo.usage.limits, today: Demo.usage.today)
                        .frame(width: 160, height: 72)
                        .foregroundStyle(.white)
                    UsageWidgetView(limits: Demo.usage.limits, today: Demo.usage.today, style: .rings)
                        .frame(width: 160, height: 72)
                        .foregroundStyle(.white)
                }
                UsageWidgetView(limits: Demo.usage.limits, today: Demo.usage.today, style: .bars)
                    .frame(width: 160, height: 72)
                    .foregroundStyle(.white)
                Spacer()
            }
            .padding(.top, 60)
        }
    }
}

extension Demo {
    static let spawnSteps = ["Launch", "Boot", "packages", "nvim", "node", "go", "tools", "gh", "k8s", "cloudflared",
                             "zsh", "tmux", "rust", "claude", "link", "agentd", "Online"]

    /// `-demo spawn`: a machine on its way up, and one terminated a little earlier.
    static let ops: [Op] = [
        Op(id: "o1", kind: "spawn", name: "gpu-box", region: "us-east-2", type: "g6e.xlarge", disk: 500, status: "running",
           steps: spawnSteps, step: 6, detail: "Setting up ripgrep (14.1.0-1) ...", error: "",
           started: Int(Date().timeIntervalSince1970) - 412, ended: 0, instance: "i-0a1b2c3d4e5f", ip: "3.14.15.92"),
        Op(id: "o3", kind: "update", name: "us-east-1", region: "", type: "", disk: 0, status: "running",
           steps: ["Pull", "packages", "nvim", "node", "go", "tools", "gh", "k8s", "cloudflared", "zsh", "tmux", "rust", "claude", "link", "agentd"],
           step: 12, detail: "Compiling ripgrep v14.1.1", error: "",
           started: Int(Date().timeIntervalSince1970) - 95, ended: 0, instance: "", ip: ""),
        Op(id: "o2", kind: "terminate", name: "scratch", region: "us-west-2", type: "m7i.2xlarge", disk: 0, status: "done",
           steps: ["Nuke", "Terminate", "Terminated"], step: 3, detail: "", error: "",
           started: Int(Date().timeIntervalSince1970) - 1500, ended: Int(Date().timeIntervalSince1970) - 1320, instance: "i-0f9e8d7c", ip: ""),
    ]

    static let instances = [Instance(name: "us-east-1", id: "i-0f0d1533c3f74048c", region: "us-east-1", type: "g7.8xlarge",
                                     state: "running", launched: "2026-12-03T18:29:31Z")]

    /// `-demo newmachine`: the instance types of a region.
    static let types: [InstanceType] = [
        .init(type: "m7i.xlarge", category: "cpu", vcpu: 4, mem: 16, gpus: 0, gpu: "", gpuMem: 0, arch: "x86_64", price: 0.2016),
        .init(type: "c7i.4xlarge", category: "cpu", vcpu: 16, mem: 32, gpus: 0, gpu: "", gpuMem: 0, arch: "x86_64", price: 0.714),
        .init(type: "g4dn.xlarge", category: "gpu", vcpu: 4, mem: 16, gpus: 1, gpu: "NVIDIA T4", gpuMem: 16, arch: "x86_64", price: 0.526),
        .init(type: "g6.xlarge", category: "gpu", vcpu: 4, mem: 16, gpus: 1, gpu: "NVIDIA L4", gpuMem: 24, arch: "x86_64", price: 0.8048),
        .init(type: "g5.xlarge", category: "gpu", vcpu: 4, mem: 16, gpus: 1, gpu: "NVIDIA A10G", gpuMem: 24, arch: "x86_64", price: 1.006),
        .init(type: "g6e.xlarge", category: "gpu", vcpu: 4, mem: 32, gpus: 1, gpu: "NVIDIA L40S", gpuMem: 48, arch: "x86_64", price: 1.861),
        .init(type: "g6e.12xlarge", category: "gpu", vcpu: 48, mem: 384, gpus: 4, gpu: "NVIDIA L40S", gpuMem: 192, arch: "x86_64", price: 10.493),
        .init(type: "p5.48xlarge", category: "gpu", vcpu: 192, mem: 2048, gpus: 8, gpu: "NVIDIA H100", gpuMem: 640, arch: "x86_64", price: 55.04),
    ]
}

/// `-demo spawnactivity`: a spawn's Live Activity as the lock screen shows it.
struct MachineActivityDemo: View {
    var body: some View {
        let op = Demo.ops[0]
        ZStack {
            LinearGradient(colors: [.indigo, .teal, .orange], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack {
                Spacer()
                MachineActivityView(attributes: .init(id: op.id, kind: op.kind, name: op.name, driver: "us-east-1"),
                                    state: .init(status: op.status, steps: op.steps, step: op.step, detail: op.detail, started: op.started, error: ""))
                    .padding(16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .padding(.horizontal, 12)
                Spacer().frame(height: 120)
            }
        }
    }
}

extension Demo {
    /// For layout.log: where the navigation bar puts its buttons (its margins, and each button's
    /// frame on screen), to check the app's margin against it.
    @MainActor static func logBars() {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
        func walk(_ v: UIView) {
            if let bar = v as? UINavigationBar {
                let m = bar.directionalLayoutMargins
                layoutLog.notice("bar margins \(Double(m.leading), format: .fixed(precision: 1)) \(Double(m.trailing), format: .fixed(precision: 1)) width \(Double(bar.bounds.width), format: .fixed(precision: 1))")
                func buttons(_ u: UIView) {
                    if u is UIControl, u.bounds.width > 20, u.bounds.width < 120 {
                        let f = u.convert(u.bounds, to: window)
                        layoutLog.notice("bar button minX \(Double(f.minX), format: .fixed(precision: 1)) maxX \(Double(f.maxX), format: .fixed(precision: 1)) w \(Double(f.width), format: .fixed(precision: 1)) right gap \(Double(window.bounds.width - f.maxX), format: .fixed(precision: 1))")
                    }
                    u.subviews.forEach(buttons)
                }
                buttons(bar)
            }
            v.subviews.forEach(walk)
        }
        walk(window)
    }
}

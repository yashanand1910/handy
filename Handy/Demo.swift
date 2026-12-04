import Foundation

/// Sample data for CI screenshots: launch with `-demo list|chat|busy|first|reply`
/// (first: a chat just started, only your prompt so far; reply: then a short reply you haven't seen). Never touches the network.
enum Demo {
    static var screen: String? { UserDefaults.standard.string(forKey: "demo") }

    static let host = Host(name: "us-east-1", url: "https://demo.invalid", online: true)

    static func agent(busy: Bool) -> Agent {
        Agent(id: "s1", cwd: "/home/me/code/handy", target: "main:1.0", title: "Fix flaky reconnect test",
              attach: "tmux attach -t %1", status: busy ? "working" : "idle", prompt: nil,
              activity: busy ? "Running the test suite" : nil, done: busy ? 2 : 4, total: 4,
              queued: nil, failed: nil, last: "m6",
              todos: [
                  Todo(text: "Reproduce the flake", status: "completed"),
                  Todo(text: "Find the race", status: "completed"),
                  Todo(text: busy ? "Running the test suite" : "Run the suite", status: busy ? "in_progress" : "completed"),
                  Todo(text: "Write it up", status: busy ? "pending" : "completed"),
              ],
              updated: Int(Date().timeIntervalSince1970) - 90, frontend: "nvim")
    }

    static func state(busy: Bool) -> HostState {
        let other = Agent(id: "s2", cwd: "/home/me/code/dotfiles", target: "dots:2.0", title: "Tidy tmux config",
                          attach: nil, status: "waiting", prompt: nil, activity: "Allow Bash: git push?",
                          done: 0, total: 0, queued: nil, failed: nil, last: "x9", todos: nil,
                          updated: Int(Date().timeIntervalSince1970) - 600, frontend: "terminal")
        return HostState(host: "us-east-1", sessions: [agent(busy: busy), other], windows: [], repos: [])
    }

    static let messages: [Message] = [
        Message(id: "m1", role: "user", text: "The **reconnect** test flakes about 1 in 5 runs. Can you find out why?"),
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
        Message(id: "m3", role: "user", text: "Nice. Also check the `seen` endpoint while you're there"),
        Message(id: "t4", role: "tool", text: "Edit: live.go"),
        Message(id: "m6", role: "assistant", text: "Done: `/seen` now ends the Live Activity right away.\n\n- Added a test\n- Deployed to **us-east-1**"),
    ]
}

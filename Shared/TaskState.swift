import SwiftUI

/// One colour rule for every task-like thing (tool steps, todos, sessions, the Live
/// Activity): active is the accent colour, done is grey (with a green tick), not started is
/// plain, needs you is orange, paused (a plan's limit) is red.
enum TaskState {
    case pending, active, done, attention, paused

    init(_ status: String) {
        switch status {
        case "completed": self = .done
        case "in_progress", "working": self = .active
        case "waiting": self = .attention
        default: self = .pending
        }
    }

    var color: Color {
        switch self {
        case .pending: .primary
        case .active: .accentColor
        case .done: .secondary
        case .attention: .orange
        case .paused: .red
        }
    }

    /// The marker's colour: a done item's tick is green, so finished reads at a glance.
    var tint: Color {
        switch self {
        case .pending: .secondary
        case .active: .accentColor
        case .done: .green
        case .attention: .orange
        case .paused: .red
        }
    }

    var symbol: String {
        switch self {
        case .pending: "circle"
        case .active: "circle.dotted.circle"
        case .done: "checkmark.circle.fill"
        case .attention: "hand.raised.fill"
        case .paused: "pause.circle.fill"
        }
    }
}

/// How long something has been going, ticking by itself: "0:42", "12:05", "1:02:05". The
/// system draws it (no timer of ours), so it also runs on the Lock Screen between pushes. One
/// look everywhere: sessions, steps, machine ops, the Live Activities.
struct Elapsed: View {
    let since: Int // unix seconds

    var body: some View {
        Text(Date(timeIntervalSince1970: TimeInterval(since)), style: .timer)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            // A timer takes all the width it's offered: only what an hour-long one needs
            .frame(maxWidth: 56, alignment: .trailing)
            .foregroundStyle(.secondary)
    }
}

/// How long something took, in a word: "42s", "3m", "1h 5m".
func spanText(_ seconds: Int) -> String {
    let s = max(0, seconds)
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    return "\(s / 3600)h \(s % 3600 / 60)m"
}

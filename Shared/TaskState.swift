import SwiftUI

/// One colour rule for every task-like thing (tool steps, todos, sessions, the Live
/// Activity): active is the accent colour, done is grey (with a green tick), not started is
/// plain, needs you is orange.
enum TaskState {
    case pending, active, done, attention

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
        }
    }

    /// The marker's colour: a done item's tick is green, so finished reads at a glance.
    var tint: Color {
        switch self {
        case .pending: .secondary
        case .active: .accentColor
        case .done: .green
        case .attention: .orange
        }
    }

    var symbol: String {
        switch self {
        case .pending: "circle"
        case .active: "circle.dotted.circle"
        case .done: "checkmark.circle.fill"
        case .attention: "hand.raised.fill"
        }
    }
}

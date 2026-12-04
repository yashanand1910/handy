import SwiftUI

/// The Live Activity's views (lock screen and Dynamic Island), shared with the app so its demo
/// mode can show them for CI screenshots. On the system's own see-through background.
struct LockScreenView: View {
    let host: String
    let state: AgentsAttributes.ContentState

    private var lines: [AgentsAttributes.Line] { state.sessions ?? [] }
    private var lead: AgentsAttributes.Line? { lines.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "smallcircle.filled.circle")
                Text(host)
                Spacer(minLength: 8)
                ActivityCounts(state: state)
            }
            .font(.caption.weight(.semibold))

            if let lead {
                LeadView(line: lead)
            } else if !state.title.isEmpty {
                // From an agentd that predates rows
                LeadView(line: .init(title: state.title, status: state.waiting > 0 ? "waiting" : state.working > 0 ? "working" : "done",
                                     step: state.step, done: state.done, total: state.total, queued: 0))
            } else {
                Text("All quiet").font(.subheadline).foregroundStyle(.secondary)
            }

            if lines.count > 1 {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(lines.dropFirst().enumerated()), id: \.offset) { _, line in
                        ActivityRow(line: line)
                    }
                }
            }
        }
    }
}

/// A tool step's icon from its summary ("Bash: Run tests"), for the chat and the activity.
func toolIcon(_ summary: String) -> String {
    switch summary.prefix(while: { $0 != ":" }) {
    case "Bash": return "terminal"
    case "Read": return "doc.text"
    case "Edit", "Write", "MultiEdit", "NotebookEdit": return "pencil"
    case "Grep", "Glob": return "magnifyingglass"
    case "WebFetch", "WebSearch": return "globe"
    case "Agent", "Task": return "person.2"
    case "TodoWrite", "TaskCreate", "TaskUpdate": return "checklist"
    default: return "wrench.and.screwdriver"
    }
}

/// Every line on the activity: an icon right-aligned in this column, then text after `gap`,
/// so all text starts at the same edge as the titles.
private let iconColumn: CGFloat = 18
private let gap: CGFloat = 6

/// The lead session: what it is, what it's doing, how far along.
private struct LeadView: View {
    let line: AgentsAttributes.Line

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: gap) {
                StatusIcon(status: line.status).frame(width: iconColumn, alignment: .trailing)
                Text(line.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if line.queued > 0 { QueuedTag(count: line.queued) }
            }
            if let steps = line.steps, !steps.isEmpty {
                // Alone on the activity: its latest steps, the current one highlighted
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                        let current = i == steps.count - 1 && line.status == "working"
                        HStack(spacing: gap) {
                            Image(systemName: current ? "circle.dotted.circle" : "checkmark.circle.fill")
                                .foregroundStyle(current ? TaskState.active.tint : TaskState.done.tint)
                                .frame(width: iconColumn, alignment: .trailing)
                            Text(step).lineLimit(1)
                                .foregroundStyle(current ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                .fontWeight(current ? .semibold : .regular)
                        }
                        .font(.caption2)
                    }
                }
            } else if !line.step.isEmpty {
                Text(line.step).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .padding(.leading, iconColumn + gap)
            }
            if line.total > 0 {
                HStack(spacing: 8) {
                    Segments(done: line.done, total: line.total, active: line.status == "working")
                    Text("\(line.done)/\(line.total)").font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary)
                }
                .padding(.leading, iconColumn + gap)
            }
        }
    }
}

/// Another session, in one line.
private struct ActivityRow: View {
    let line: AgentsAttributes.Line

    var body: some View {
        HStack(spacing: gap) {
            StatusIcon(status: line.status).font(.caption2).frame(width: iconColumn, alignment: .trailing)
            Text(line.title).font(.caption).lineLimit(1)
            Spacer(minLength: 4)
            if line.queued > 0 { QueuedTag(count: line.queued) }
            if line.total > 0 {
                Segments(done: line.done, total: line.total, active: line.status == "working").frame(width: 44)
            }
        }
    }
}

/// Counts that matter, each with its icon and colour; zeros are left out.
struct ActivityCounts: View {
    let state: AgentsAttributes.ContentState

    var body: some View {
        HStack(spacing: 8) {
            if state.waiting > 0 { count("hand.raised.fill", state.waiting, TaskState.attention.tint) }
            if state.working > 0 { count("sparkle", state.working, TaskState.active.tint) }
            if (state.queued ?? 0) > 0 { count("clock", state.queued ?? 0, .secondary) }
            if state.finished > 0 { count("checkmark.circle.fill", state.finished, TaskState.done.tint) }
        }
        .font(.caption.weight(.semibold).monospacedDigit())
    }

    private func count(_ symbol: String, _ n: Int, _ color: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).foregroundStyle(color)
            Text("\(n)")
        }
    }
}

/// Progress as one segment per todo: done in green, the current one in the accent colour,
/// the rest faint. Many todos become a continuous bar.
struct Segments: View {
    let done: Int
    let total: Int
    let active: Bool

    var body: some View {
        if total <= 12 {
            HStack(spacing: 2) {
                ForEach(0..<total, id: \.self) { i in
                    Capsule().fill(color(i)).frame(height: 4)
                }
            }
        } else {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.25))
                    Capsule().fill(TaskState.done.tint).frame(width: g.size.width * CGFloat(done) / CGFloat(max(total, 1)))
                }
            }
            .frame(height: 4)
        }
    }

    private func color(_ i: Int) -> Color {
        if i < done { return TaskState.done.tint }
        if i == done && active { return TaskState.active.tint }
        return .secondary.opacity(0.25)
    }
}

private struct StatusIcon: View {
    let status: String

    var body: some View {
        switch status {
        case "waiting": Image(systemName: "hand.raised.fill").foregroundStyle(TaskState.attention.tint)
        case "working": Image(systemName: "sparkle").foregroundStyle(TaskState.active.tint)
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(TaskState.done.tint)
        default: Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }
}

private struct QueuedTag: View {
    let count: Int

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "clock")
            Text("\(count)")
        }
        .font(.caption2.weight(.semibold).monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

/// The lead session's progress as a small ring, for the Dynamic Island.
struct LeadRing: View {
    let state: AgentsAttributes.ContentState

    var body: some View {
        let lead = state.sessions?.first
        if state.waiting > 0 {
            Image(systemName: "hand.raised.fill").foregroundStyle(TaskState.attention.tint)
        } else if let lead, lead.total > 0 {
            ZStack {
                Circle().stroke(.secondary.opacity(0.3), lineWidth: 2.5)
                Circle().trim(from: 0, to: CGFloat(lead.done) / CGFloat(lead.total))
                    .stroke(TaskState.done.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
        } else {
            Image(systemName: "smallcircle.filled.circle").foregroundStyle(state.working > 0 ? TaskState.active.tint : .secondary)
        }
    }
}

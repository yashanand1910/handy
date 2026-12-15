import SwiftUI

/// The Live Activity's views (lock screen and Dynamic Island), shared with the app so its demo
/// mode can show them for CI screenshots. On the system's own see-through background.
struct LockScreenView: View {
    let host: String
    let state: AgentsAttributes.ContentState

    /// The lock screen's Live Activity is at most 160pt tall; the widget pads it by 16.
    static let maxHeight: CGFloat = 128

    private var lines: [AgentsAttributes.Line] {
        if let s = state.sessions { return s }
        // From an agentd that predates rows
        if state.title.isEmpty { return [] }
        return [.init(title: state.title, status: state.waiting > 0 ? "waiting" : state.working > 0 ? "working" : "done",
                      step: state.step, done: state.done, total: state.total, queued: 0)]
    }

    var body: some View {
        // As many sessions as fit, one line each; then, in the room left, what each is doing
        // (every session's latest step before any session's second)
        FitStack(maxHeight: Self.maxHeight) {
            HStack(spacing: 6) {
                Image(systemName: "smallcircle.filled.circle")
                Text(host)
                Spacer(minLength: 8)
                ActivityCounts(state: state)
            }
            .font(.caption.weight(.semibold))
            .fit(rank: -1, before: 0)

            if lines.isEmpty {
                Text("All quiet").font(.subheadline).foregroundStyle(.secondary).fit(rank: 0, before: 8)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                ActivityRow(line: line).fit(rank: i, before: i == 0 ? 8 : 6)
                let steps = stepLines(line)
                ForEach(Array(steps.enumerated()), id: \.offset) { j, step in
                    let current = j == steps.count - 1 && line.status != "done"
                    StepLine(text: step, current: current)
                        .fit(rank: 1000 + (steps.count - 1 - j) * 100 + i, before: 2, under: i)
                }
            }
        }
    }

    /// What it asks you, or its latest steps (an agentd that sends no steps: its current one).
    private func stepLines(_ line: AgentsAttributes.Line) -> [String] {
        if line.status != "waiting", let steps = line.steps, !steps.isEmpty { return steps }
        return line.step.isEmpty ? [] : [line.step]
    }
}

/// The space between a line's icon and its text, and the icon's width: steps start where
/// titles do.
private let gap: CGFloat = 6
private let iconWidth: CGFloat = 14

/// A session, in one line: how it's doing, what it is, how far along.
private struct ActivityRow: View {
    let line: AgentsAttributes.Line

    var body: some View {
        HStack(spacing: gap) {
            StatusIcon(status: line.status).font(.caption).frame(width: iconWidth)
            Text(line.title).font(.footnote.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 4)
            if line.queued > 0 { QueuedTag(count: line.queued) }
            // Paused: the time left until its limit resets. Otherwise how long it's been working,
            // in the background or waiting for you
            if line.status == "blocked", let until = line.until {
                Elapsed(since: until).font(.caption2.weight(.medium))
            } else if let since = line.since, line.status != "done" {
                Elapsed(since: since).font(.caption2.weight(.medium))
            }
            if line.total > 0 {
                Segments(done: line.done, total: line.total, active: line.status == "working").frame(width: 44)
            }
        }
    }
}

/// One step under its session's title. What it asks you reads first; a finished step is a footnote.
private struct StepLine: View {
    let text: String
    let current: Bool

    var body: some View {
        Text(text).font(.caption2).fontWeight(current ? .medium : .regular).lineLimit(1)
            .foregroundStyle(current ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(.leading, iconWidth + gap)
    }
}

/// Stacks its views top to bottom, showing only those that fit in `maxHeight`: lowest rank
/// first, then the next, while there's room. The rest take no space.
private struct FitStack: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let shown = fit(width: width, height: min(proposal.height ?? maxHeight, maxHeight), subviews)
        return CGSize(width: width, height: shown.last.map { $0.y + $0.height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let shown = fit(width: bounds.width, height: bounds.height, subviews)
        for (i, view) in subviews.enumerated() {
            if let s = shown.first(where: { $0.index == i }) {
                view.place(at: CGPoint(x: bounds.minX, y: bounds.minY + s.y), proposal: .init(width: bounds.width, height: s.height))
            } else {
                view.place(at: bounds.origin, proposal: .zero)
            }
        }
    }

    /// The views that fit, in order, with where each goes.
    private func fit(width: CGFloat, height: CGFloat, _ subviews: Subviews) -> [(index: Int, y: CGFloat, height: CGFloat)] {
        let heights = subviews.map { $0.sizeThatFits(.init(width: width, height: nil)).height }
        var chosen = Set<Int>()
        func total(_ set: Set<Int>) -> CGFloat {
            var h: CGFloat = 0, first = true
            for i in set.sorted() {
                h += (first ? 0 : subviews[i][FitBefore.self]) + heights[i]
                first = false
            }
            return h
        }
        var ranks = Set<Int>()
        for i in subviews.indices.sorted(by: { subviews[$0][FitRank.self] < subviews[$1][FitRank.self] }) {
            // A step goes only under a title that's shown
            if let under = subviews[i][FitUnder.self], !ranks.contains(under) { continue }
            var next = chosen
            next.insert(i)
            if total(next) <= height + 0.5 {
                chosen = next
                ranks.insert(subviews[i][FitRank.self])
            }
        }
        var out: [(index: Int, y: CGFloat, height: CGFloat)] = []
        var y: CGFloat = 0
        for i in chosen.sorted() {
            if !out.isEmpty { y += subviews[i][FitBefore.self] }
            out.append((i, y, heights[i]))
            y += heights[i]
        }
        return out
    }
}

private struct FitRank: LayoutValueKey { static let defaultValue = 0 }
private struct FitBefore: LayoutValueKey { static let defaultValue: CGFloat = 0 }
private struct FitUnder: LayoutValueKey { static let defaultValue: Int? = nil }

private extension View {
    /// For FitStack: which goes in first (lowest rank), the space above it, and the rank of
    /// the view it belongs under. Clipped and squeezable, so one left out draws nothing.
    func fit(rank: Int, before: CGFloat, under: Int? = nil) -> some View {
        frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading).clipped()
            .layoutValue(key: FitRank.self, value: rank)
            .layoutValue(key: FitBefore.self, value: before)
            .layoutValue(key: FitUnder.self, value: under)
    }
}

/// Counts that matter, each with its icon and colour; zeros are left out.
struct ActivityCounts: View {
    let state: AgentsAttributes.ContentState

    var body: some View {
        HStack(spacing: 8) {
            if state.waiting > 0 { count("hand.raised.fill", state.waiting, TaskState.attention.tint) }
            if state.working > 0 { count("sparkle", state.working, TaskState.active.tint) }
            if (state.blocked ?? 0) > 0 { count(TaskState.paused.symbol, state.blocked ?? 0, TaskState.paused.tint) }
            if (state.background ?? 0) > 0 { count("hourglass", state.background ?? 0, TaskState.active.tint) }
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
        case "background": Image(systemName: "hourglass").foregroundStyle(TaskState.active.tint)
        case "blocked": Image(systemName: TaskState.paused.symbol).foregroundStyle(TaskState.paused.tint)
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

/// Every count in the Dynamic Island's few points: just the numbers, each over a mark in its
/// colour (needs you orange, working the accent colour, background the same but dotted, done
/// green). Zeros are left out.
struct CountMarks: View {
    struct Item: Identifiable {
        let id: String
        let count: Int
        let color: Color
        var dotted = false
    }

    let items: [Item]

    var body: some View {
        HStack(spacing: 5) {
            ForEach(items) { item in
                VStack(spacing: 1) {
                    Text("\(item.count)")
                        .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                        .contentTransition(.numericText(value: Double(item.count)))
                    if item.dotted {
                        HStack(spacing: 1.5) {
                            ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 2.5, height: 2.5) }
                        }
                        .foregroundStyle(item.color)
                    } else {
                        Capsule().fill(item.color).frame(width: 10.5, height: 2.5)
                    }
                }
            }
        }
    }
}

extension AgentsAttributes.ContentState {
    /// What's happening now, for the island's leading side: needs you, working.
    var nowCounts: [CountMarks.Item] {
        [.init(id: "waiting", count: waiting, color: TaskState.attention.tint),
         .init(id: "working", count: working, color: TaskState.active.tint)].filter { $0.count > 0 }
    }

    /// What's waiting or over, for its trailing side: paused, background, done.
    var laterCounts: [CountMarks.Item] {
        [.init(id: "blocked", count: blocked ?? 0, color: TaskState.paused.tint),
         .init(id: "background", count: background ?? 0, color: TaskState.active.tint, dotted: true),
         .init(id: "done", count: finished, color: TaskState.done.tint)].filter { $0.count > 0 }
    }
}

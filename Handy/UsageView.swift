import Charts
import SwiftUI

/// Every machine's usage, combined. Limits belong to a Claude account, so machines on the
/// same account share one set (the freshest report wins); tokens are each machine's own and
/// add up.
struct UsageSummary {
    struct Account: Identifiable {
        let id: String
        let email: String
        let machines: [String]
        let limits: [Usage.Limit]
        let fetched: Date?
    }

    let accounts: [Account]
    let byMachine: [(machine: String, usage: Usage)]

    init(_ usage: [String: Usage]) {
        byMachine = usage.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        var groups: [String: [(String, Usage)]] = [:]
        for (machine, u) in byMachine where !u.limits.isEmpty {
            groups[u.account.isEmpty ? machine : u.account, default: []].append((machine, u))
        }
        accounts = groups.map { id, members in
            let freshest = members.max { ($0.1.fetched ?? .distantPast) < ($1.1.fetched ?? .distantPast) }!.1
            return Account(id: id, email: freshest.email, machines: members.map(\.0).sorted(),
                           limits: freshest.limits, fetched: freshest.fetched)
        }
        .sorted { $0.machines.first ?? "" < $1.machines.first ?? "" }
    }

    var isEmpty: Bool { byMachine.isEmpty }
    var today: Int { byMachine.reduce(0) { $0 + $1.usage.today } }
    var week: Int { byMachine.reduce(0) { $0 + $1.usage.week } }
    /// The last 7 days, summed over machines.
    var days: [Int] {
        (0..<7).map { i in byMachine.reduce(0) { $0 + ($1.usage.days.indices.contains(i) ? $1.usage.days[i].tokens : 0) } }
    }

    func merged(_ pick: (Usage) -> [Usage.Count], machineLabels: Bool) -> [Usage.Count] {
        var total: [String: Int] = [:]
        for (machine, u) in byMachine {
            for c in pick(u) {
                total[machineLabels && byMachine.count > 1 ? "\(c.name) · \(machine)" : c.name, default: 0] += c.tokens
            }
        }
        return total.map { Usage.Count(name: $0.key, tokens: $0.value) }.sorted { $0.tokens > $1.tokens }
    }
}

/// Top of Home: the plan's limits as rings, and today's tokens with the week behind them.
/// Tap for everything.
struct UsageCard: View {
    @Environment(Store.self) private var store
    @State private var open = false

    var body: some View {
        let s = UsageSummary(store.usage)
        if !s.isEmpty {
            Button { open = true } label: {
                HStack(alignment: .center, spacing: 14) {
                    // One account's rings; with several, the first (the rest are in the sheet)
                    if let account = s.accounts.first {
                        ForEach(account.limits, id: \.label) { l in LimitRing(limit: l) }
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(tokens(s.today)).font(.title3.weight(.semibold).monospacedDigit())
                        Text("tokens today").font(.caption2).foregroundStyle(.secondary)
                        Sparkline(values: s.days).frame(width: 64, height: 16)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .sheet(isPresented: $open) { UsageView() }
            .accessibilityLabel("Claude usage")
        }
    }
}

/// A limit as a ring: how much is used, in the colour of how close it is.
struct LimitRing: View {
    let limit: Usage.Limit

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 4)
                Circle().trim(from: 0, to: min(limit.percent / 100, 1))
                    .stroke(limitColor(limit), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(limit.percent.rounded()))").font(.caption.weight(.semibold).monospacedDigit())
            }
            .frame(width: 38, height: 38)
            Text(shortLabel(limit.label)).font(.caption2.weight(.medium))
            if let r = limit.resets {
                Text(untilReset(r)).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// Everything: limits per account with exact resets, then tokens by day, machine, model and
/// project.
struct UsageView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let s = UsageSummary(store.usage)
        NavigationStack {
            List {
                ForEach(s.accounts) { account in
                    Section {
                        ForEach(account.limits, id: \.label) { l in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(l.label).font(.subheadline.weight(.medium))
                                    Spacer()
                                    Text("\(Int(l.percent.rounded()))% used").font(.subheadline.monospacedDigit())
                                        .foregroundStyle(limitColor(l))
                                }
                                ProgressView(value: min(l.percent, 100), total: 100).tint(limitColor(l))
                                if let r = l.resets {
                                    Text("Resets \(r.formatted(.dateTime.weekday(.abbreviated).hour().minute())) · in \(untilReset(r))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text(s.accounts.count > 1 ? account.email : "Limits")
                    } footer: {
                        if s.accounts.count > 1 || s.byMachine.count > 1 {
                            Text("From \(account.machines.joined(separator: ", "))")
                        }
                    }
                }

                Section("Tokens") {
                    HStack {
                        stat("Today", s.today)
                        Divider()
                        stat("This week", s.week)
                    }
                    Chart {
                        ForEach(s.byMachine, id: \.machine) { m in
                            ForEach(Array(m.usage.days.enumerated()), id: \.offset) { _, d in
                                BarMark(x: .value("Day", dayLabel(d.date)), y: .value("Tokens", d.tokens))
                                    .foregroundStyle(by: .value("Machine", m.machine))
                            }
                        }
                    }
                    .chartLegend(s.byMachine.count > 1 ? .visible : .hidden)
                    .chartYAxis { AxisMarks { v in AxisValueLabel { if let n = v.as(Int.self) { Text(tokens(n)) } } } }
                    .frame(height: 140)
                    .padding(.vertical, 4)
                }

                if s.byMachine.count > 1 {
                    Section("By machine, this week") {
                        bars(s.byMachine.map { Usage.Count(name: $0.machine, tokens: $0.usage.week) }.sorted { $0.tokens > $1.tokens })
                    }
                }
                Section("By model, this week") { bars(s.merged({ $0.models }, machineLabels: false)) }
                Section("By project, this week") { bars(Array(s.merged({ $0.projects }, machineLabels: true).prefix(5))) }
            }
            .navigationTitle("Claude usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "checkmark") { dismiss() } }
            .refreshable { await store.loadUsage() }
        }
        .presentationDetents([.medium, .large])
    }

    private func stat(_ title: String, _ n: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(tokens(n)).font(.title2.weight(.semibold).monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func bars(_ counts: [Usage.Count]) -> some View {
        let top = max(counts.first?.tokens ?? 1, 1)
        ForEach(counts, id: \.name) { c in
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(c.name).font(.subheadline).lineLimit(1)
                    Spacer()
                    Text(tokens(c.tokens)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                GeometryReader { g in
                    Capsule().fill(.tint).frame(width: max(4, g.size.width * CGFloat(c.tokens) / CGFloat(top)))
                }
                .frame(height: 4)
            }
        }
    }
}

/// Seven days as small bars, today last.
struct Sparkline: View {
    let values: [Int]

    var body: some View {
        let top = max(values.max() ?? 1, 1)
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(values.enumerated()), id: \.offset) { i, v in
                Capsule()
                    .fill(i == values.count - 1 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary.opacity(0.4)))
                    .frame(height: max(2, 16 * CGFloat(v) / CGFloat(top)))
            }
        }
    }
}

/// Green-blue while there's room, orange near the limit, red at it (agentd's severity wins).
func limitColor(_ l: Usage.Limit) -> Color {
    switch l.severity {
    case "critical": return .red
    case "warning": return .orange
    default: return l.percent >= 90 ? .red : l.percent >= 75 ? .orange : .accentColor
    }
}

func shortLabel(_ label: String) -> String {
    switch label {
    case "5-hour": "5h"
    case "Week": "Week"
    default: label.replacingOccurrences(of: "Week · ", with: "")
    }
}

/// "2h 10m", "3d 4h", "12m"
func untilReset(_ date: Date) -> String {
    let s = max(0, Int(date.timeIntervalSinceNow))
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)m" }
    return "\(m)m"
}

/// 2.7M, 413K, 950
func tokens(_ n: Int) -> String {
    switch n {
    case 1_000_000...: String(format: "%.1fM", Double(n) / 1_000_000)
    case 1_000...: "\(n / 1_000)K"
    default: "\(n)"
    }
}

private func dayLabel(_ date: String) -> String {
    guard let d = Usage.date(date + "T00:00:00Z") else { return date }
    return d.formatted(.dateTime.weekday(.abbreviated)) // unique within a week (narrow repeats T and S)
}

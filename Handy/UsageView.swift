import Charts
import SwiftUI

/// Top of Home: Claude's limits as rings, the other plans in a word each, and today's tokens
/// with the week behind them. Tap for everything.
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
                    if !s.plans.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(s.plans, id: \.plan) { PlanBadge(plan: $0) }
                        }
                        .padding(.leading, 2)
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
            .accessibilityLabel("Usage")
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
                TimelineView(.everyMinute) { context in
                    Text(untilReset(r, at: context.date)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// A plan beside Claude's rings: whether ChatGPT has room (OpenAI reports no percent or
/// reset, only a refusal), OpenRouter's credit left.
struct PlanBadge: View {
    let plan: Usage.Plan

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(plan.name).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            Group {
                if plan.limitedSince != nil {
                    Text("Limit reached").foregroundStyle(.red)
                } else if let balance = plan.balance {
                    Text("\(balance.formatted(.currency(code: "USD"))) left").foregroundStyle(plan.low ? .orange : .primary)
                } else if plan.plan == "chatgpt" {
                    Text("Available")
                } else {
                    Text("\(tokens(plan.tokens)) this week")
                }
            }
            .font(.caption.weight(.semibold).monospacedDigit())
            .contentTransition(.numericText())
        }
        .lineLimit(1)
        .animation(.snappy, value: plan)
    }
}

/// Everything: limits per account with exact resets, the other plans, then tokens by day,
/// machine, model and project.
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
                                    TimelineView(.everyMinute) { context in
                                        Text("Resets \(r.formatted(.dateTime.weekday(.abbreviated).hour().minute())) · in \(untilReset(r, at: context.date))")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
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

                if !s.plans.isEmpty {
                    Section {
                        ForEach(s.plans, id: \.plan) { p in PlanRow(plan: p) }
                    } header: {
                        Text("Other plans")
                    } footer: {
                        if s.plans.contains(where: { $0.plan == "chatgpt" }) {
                            Text("ChatGPT totals count tokens from Handy sessions (UTC), excluding cache reads. For plan and app limits, open ChatGPT usage settings.")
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
            .navigationTitle("Usage")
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

/// A plan in full: ChatGPT's Handy tokens, OpenRouter's credit as a bar, and where to manage it.
private struct PlanRow: View {
    let plan: Usage.Plan

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(plan.name).font(.subheadline.weight(.medium))
                Spacer()
                if plan.plan == "chatgpt" {
                    VStack(alignment: .trailing, spacing: 3) {
                        if let today = plan.today {
                            Text("\(tokens(today)) tokens today")
                        }
                        Text("\(tokens(plan.tokens)) tokens in the last 7 days")
                    }
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: plan)
                } else if let balance = plan.balance {
                    Text("\(balance.formatted(.currency(code: "USD"))) left").font(.subheadline.monospacedDigit())
                        .foregroundStyle(plan.low ? .orange : .secondary)
                } else {
                    Text("\(tokens(plan.tokens)) this week").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let balance = plan.balance, let credits = plan.credits, credits > 0 {
                ProgressView(value: min(max(credits - balance, 0), credits), total: credits).tint(plan.low ? .orange : .accentColor)
                Text("\((plan.spent ?? 0).formatted(.currency(code: "USD"))) this week · \(tokens(plan.tokens)) tokens · \(credits.formatted(.currency(code: "USD"))) bought")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let since = plan.limitedSince {
                Text("Usage limit reached \(since.formatted(.relative(presentation: .named))). OpenAI doesn't say when it resets: ChatGPT's usage settings do. Handy checks every half hour.")
                    .font(.caption).foregroundStyle(.red)
            }
            if let url = URL(string: plan.manage) {
                Link(plan.balance != nil ? "Add credits" : "Manage usage", destination: url).font(.caption.weight(.medium))
            }
        }
        .padding(.vertical, 2)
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

private func dayLabel(_ date: String) -> String {
    guard let d = Usage.date(date + "T00:00:00Z") else { return date }
    return d.formatted(.dateTime.weekday(.abbreviated)) // unique within a week (narrow repeats T and S)
}

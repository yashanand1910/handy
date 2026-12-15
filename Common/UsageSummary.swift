import Foundation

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
    /// ChatGPT and OpenRouter over every machine: tokens add up, limit refusals are reported,
    /// and OpenRouter's credit is the account's.
    let plans: [Usage.Plan]

    init(_ usage: [String: Usage]) {
        byMachine = usage.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        var groups: [String: [(String, Usage)]] = [:]
        for (machine, u) in byMachine where !u.limits.isEmpty {
            groups[u.account.isEmpty ? machine : u.account, default: []].append((machine, u))
        }
        accounts = groups.map { id, members in
            // Each limit from the freshest machine that reports it (not every machine reports
            // every per-model limit)
            let byFresh = members.sorted { ($0.1.fetched ?? .distantPast) > ($1.1.fetched ?? .distantPast) }
            var limits: [Usage.Limit] = []
            for (_, u) in byFresh {
                for l in u.limits where !limits.contains(where: { $0.label == l.label }) { limits.append(l) }
            }
            let order = members.max { $0.1.limits.count < $1.1.limits.count }!.1.limits.map(\.label)
            limits.sort { (order.firstIndex(of: $0.label) ?? .max) < (order.firstIndex(of: $1.label) ?? .max) }
            let freshest = byFresh[0].1
            return Account(id: id, email: freshest.email, machines: members.map(\.0).sorted(),
                           limits: limits, fetched: freshest.fetched)
        }
        .sorted { $0.machines.first ?? "" < $1.machines.first ?? "" }
        let utcDay = String(Date.now.ISO8601Format().prefix(10))
        var merged: [Usage.Plan] = []
        for (_, u) in byMachine {
            for var p in u.plans ?? [] {
                if u.days.last?.date != utcDay { p.today = nil }
                guard let i = merged.firstIndex(where: { $0.plan == p.plan }) else { merged.append(p); continue }
                let m = merged[i]
                // Don't show a partial daily total caused by missing or stale reports.
                let today = m.today.flatMap { first in p.today.map { first + $0 } }
                merged[i] = Usage.Plan(plan: m.plan, name: m.name, tokens: m.tokens + p.tokens, today: today,
                                       limited: [m.limited, p.limited].compactMap { $0 }.min(),
                                       balance: m.balance ?? p.balance, credits: m.credits ?? p.credits,
                                       spent: m.spent ?? p.spent, manage: m.manage)
            }
        }
        plans = merged.sorted { $0.plan < $1.plan }
    }

    /// The first plan that needs you, for the widgets
    var alert: String? { plans.lazy.compactMap(\.alert).first }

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

func shortLabel(_ label: String) -> String {
    switch label {
    case "5-hour": "5h"
    case "Week": "Week"
    default: label.replacingOccurrences(of: "Week · ", with: "")
    }
}

/// "3d", "2h", "<1h": the bars widget's short form
func roughlyUntil(_ date: Date) -> String {
    let s = max(0, Int(date.timeIntervalSinceNow))
    if s >= 86400 { return "\(s / 86400)d" }
    if s >= 3600 { return "\(s / 3600)h" }
    return "<1h"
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

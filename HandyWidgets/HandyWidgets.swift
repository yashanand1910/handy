import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct HandyWidgets: WidgetBundle {
    var body: some Widget {
        AgentsLiveActivity()
        MachineLiveActivity()
        OpenHandyControl()
        UsageWidget()
        LimitsWidget()
        LimitBarsWidget()
    }
}

/// Just the limit rings, bigger: the same slot without the token count.
struct LimitsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: UsageEntry.limitsKind, provider: UsageProvider()) { entry in
            UsageWidgetView(limits: entry.limits, today: entry.today, style: .rings)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Claude limits")
        .description("Your 5-hour and weekly limits as large rings.")
        .supportedFamilies([.accessoryRectangular])
    }
}

/// The limits as horizontal bars, one per row.
struct LimitBarsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: UsageEntry.barsKind, provider: UsageProvider(bars: true)) { entry in
            UsageWidgetView(limits: entry.limits, today: entry.today, alert: entry.alert, style: .bars, date: entry.date)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Claude limits (bars)")
        .description("Your 5-hour and weekly limits as bars, plus a ChatGPT limit reached or OpenRouter credit running low.")
        .supportedFamilies([.accessoryRectangular])
    }
}

/// Usage on the lock screen: the rectangular slot under the time. Claude's limits, and a
/// ChatGPT limit reached or OpenRouter credit running low when they happen.
struct UsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: UsageEntry.kind, provider: UsageProvider()) { entry in
            UsageWidgetView(limits: entry.limits, today: entry.today, alert: entry.alert)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Usage")
        .description("Your Claude limits and today's tokens, plus a ChatGPT limit reached or OpenRouter credit running low.")
        .supportedFamilies([.accessoryRectangular])
    }
}

struct UsageEntry: TimelineEntry {
    static let kind = "dev.yashanand.handy.usage"
    static let limitsKind = "dev.yashanand.handy.limits"
    static let barsKind = "dev.yashanand.handy.limitbars"
    var date: Date
    let limits: [Usage.Limit]
    let today: Int?
    var alert: String? = nil // another plan that needs you
}

/// Asks every machine for usage (limits are the account's, so any one will do; tokens add
/// up). Pairings tell us which machines there are. iOS decides how often: about
/// every 15 minutes at best. Each machine's last report is kept, so an unreachable machine
/// shows what it said last instead of nothing.
struct UsageProvider: TimelineProvider {
    var bars = false

    func placeholder(in context: Context) -> UsageEntry {
        UsageEntry(date: .now, limits: ["5-hour", "Week"].map { .init(label: $0, percent: 40, severity: "normal", resetsAt: "") }, today: 1_200_000)
    }

    func getSnapshot(in context: Context, completion: @escaping (UsageEntry) -> Void) {
        if context.isPreview { completion(placeholder(in: context)); return }
        Task { completion(await load()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UsageEntry>) -> Void) {
        Task {
            let entry = await load()
            // Precompute time labels locally. WidgetKit can defer the next network refresh.
            let entries = stride(from: 0, through: bars ? 60 : 0, by: 5).map { minutes in
                var next = entry
                next.date = entry.date.addingTimeInterval(Double(minutes * 60))
                return next
            }
            completion(Timeline(entries: entries, policy: .after(entry.date.addingTimeInterval(15 * 60))))
        }
    }

    private func load() async -> UsageEntry {
        let defaults = UserDefaults.standard
        func saved<T: Decodable>(_ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        let previous: [Host] = saved("machines") ?? []
        let machines = await Host.discover(seeds: Config.seeds, previous: previous) { url in
            try? await API(url: url).machines()
        }
        if machines != previous, let data = try? JSONEncoder().encode(machines) { defaults.set(data, forKey: "machines") }
        var usage: [String: Usage] = saved("usage") ?? [:]
        await withTaskGroup(of: (String, Usage?).self) { group in
            for host in machines where host.online {
                group.addTask { (host.name, try? await API(host: host).usage()) }
            }
            for await (name, u) in group {
                if let u { usage[name] = u }
            }
        }
        usage = usage.filter { name, _ in machines.contains { $0.name == name } }
        if let data = try? JSONEncoder().encode(usage) { defaults.set(data, forKey: "usage") }
        let s = UsageSummary(usage)
        return UsageEntry(date: .now, limits: s.accounts.first?.limits ?? [], today: s.isEmpty ? nil : s.today, alert: s.alert)
    }
}

/// A control for the lock screen's corner buttons, Control Center and the Action button.
struct OpenHandyControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "dev.yashanand.handy.open") {
            ControlWidgetButton(action: OpenHandyIntent()) {
                Label("Handy", systemImage: "smallcircle.filled.circle") // the logo: a ring around a dot
            }
        }
        .displayName("Open Handy")
        .description("Your Claude sessions, one tap away.")
    }
}

struct AgentsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentsAttributes.self) { context in
            // The system's see-through background. (Liquid Glass here drew over the content on
            // a device, leaving an empty pill: Live Activities don't render glass.)
            LockScreenView(host: context.attributes.label, state: context.state)
                .padding(16)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.label, systemImage: "smallcircle.filled.circle")
                        .font(.caption.weight(.semibold)).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ActivityCounts(state: s)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let lead = s.sessions?.first {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(lead.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer(minLength: 0)
                                if let since = lead.since, lead.status != "done" { Elapsed(since: since).font(.caption) }
                            }
                            if !lead.step.isEmpty {
                                Text(lead.step).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if lead.total > 0 {
                                Segments(done: lead.done, total: lead.total, active: lead.status == "working")
                            }
                        }
                    }
                }
            } compactLeading: {
                // Every count, as numbers over their colours: now on the left, later on the right
                if s.nowCounts.isEmpty {
                    Image(systemName: "smallcircle.filled.circle").foregroundStyle(.secondary)
                } else {
                    CountMarks(items: s.nowCounts)
                }
            } compactTrailing: {
                CountMarks(items: s.laterCounts)
            } minimal: {
                // Room for one: the count that matters most
                if let top = (s.nowCounts + s.laterCounts).first {
                    CountMarks(items: [top])
                } else {
                    Image(systemName: "smallcircle.filled.circle").foregroundStyle(.secondary)
                }
            }
            // Clear of the island's round corners, which cut into what sat in them
            .contentMargins(.all, 18, for: .expanded)
        }
    }
}

/// A spawn or termination, step by step, until the machine is ready or gone.
struct MachineLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MachineAttributes.self) { context in
            MachineActivityView(attributes: context.attributes, state: context.state)
                .padding(16)
        } dynamicIsland: { context in
            let a = context.attributes, s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(a.name, systemImage: machineOpSymbol(a.kind)).font(.caption.weight(.semibold)).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    OpElapsed(state: s).font(.caption)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(s.current(a.kind)).font(.subheadline.weight(.semibold)).lineLimit(1)
                        if s.failed, !s.error.isEmpty {
                            Text(s.error).font(.caption).foregroundStyle(.red).lineLimit(1)
                        } else if s.running {
                            Text(s.detail).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1, reservesSpace: true)
                        }
                        Segments(done: s.step, total: s.total, active: s.running)
                    }
                }
            } compactLeading: {
                OpRing(state: s)
            } compactTrailing: {
                Text("\(min(s.step + (s.running ? 1 : 0), s.total))/\(s.total)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            } minimal: {
                OpRing(state: s)
            }
            .contentMargins(.all, 18, for: .expanded)
        }
    }
}

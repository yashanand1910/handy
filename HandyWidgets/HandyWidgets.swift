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
        StaticConfiguration(kind: UsageEntry.barsKind, provider: UsageProvider()) { entry in
            UsageWidgetView(limits: entry.limits, today: entry.today, style: .bars)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Claude limits (bars)")
        .description("Your 5-hour and weekly limits as bars.")
        .supportedFamilies([.accessoryRectangular])
    }
}

/// Claude usage on the lock screen: the rectangular slot under the time.
struct UsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: UsageEntry.kind, provider: UsageProvider()) { entry in
            UsageWidgetView(limits: entry.limits, today: entry.today)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Claude usage")
        .description("Your 5-hour and weekly limits, and today's tokens.")
        .supportedFamilies([.accessoryRectangular])
    }
}

struct UsageEntry: TimelineEntry {
    static let kind = "dev.yashanand.handy.usage"
    static let limitsKind = "dev.yashanand.handy.limits"
    static let barsKind = "dev.yashanand.handy.limitbars"
    let date: Date
    let limits: [Usage.Limit]
    let today: Int?
}

/// Asks the built-in machines for usage (limits are the account's, so any one will do;
/// tokens add up). iOS decides how often: about every 15 minutes at best. Each machine's last
/// report is kept, so an unreachable machine shows what it said last instead of nothing.
struct UsageProvider: TimelineProvider {
    func placeholder(in context: Context) -> UsageEntry {
        UsageEntry(date: .now, limits: ["5-hour", "Week"].map { .init(label: $0, percent: 40, severity: "normal", resetsAt: "") }, today: 1_200_000)
    }

    func getSnapshot(in context: Context, completion: @escaping (UsageEntry) -> Void) {
        if context.isPreview { completion(placeholder(in: context)); return }
        Task { completion(await load()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UsageEntry>) -> Void) {
        Task { completion(Timeline(entries: [await load()], policy: .after(.now.addingTimeInterval(15 * 60)))) }
    }

    private func load() async -> UsageEntry {
        var usage: [String: Usage] = [:]
        await withTaskGroup(of: (String, Usage?).self) { group in
            for seed in Config.seeds {
                group.addTask { (seed, try? await API(url: seed).usage()) }
            }
            for await (seed, u) in group { usage[seed] = u }
        }
        let defaults = UserDefaults.standard
        var last = (defaults.data(forKey: "usage")).flatMap { try? JSONDecoder().decode([String: Usage].self, from: $0) } ?? [:]
        last.merge(usage) { _, fresh in fresh }
        last = last.filter { Config.seeds.contains($0.key) }
        if let data = try? JSONEncoder().encode(last) { defaults.set(data, forKey: "usage") }
        usage = last
        let s = UsageSummary(usage)
        return UsageEntry(date: .now, limits: s.accounts.first?.limits ?? [], today: s.isEmpty ? nil : s.today)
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
            LockScreenView(host: context.attributes.host, state: context.state)
                .padding(16)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.host, systemImage: "smallcircle.filled.circle")
                        .font(.caption.weight(.semibold)).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ActivityCounts(state: s)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let lead = s.sessions?.first {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(lead.title).font(.subheadline.weight(.semibold)).lineLimit(1)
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
                LeadRing(state: s)
            } compactTrailing: {
                if let lead = s.sessions?.first, lead.total > 0 {
                    Text("\(lead.done)/\(lead.total)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("\(s.working + s.waiting)").foregroundStyle(.secondary)
                }
            } minimal: {
                LeadRing(state: s)
            }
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
        }
    }
}

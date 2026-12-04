import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct HandyWidgets: WidgetBundle {
    var body: some Widget {
        AgentsLiveActivity()
        OpenHandyControl()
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
            // Liquid Glass instead of the system's plain see-through background (an experiment:
            // if a device doesn't render glass in Live Activities, drop this for the default)
            LockScreenView(host: context.attributes.host, state: context.state)
                .padding(16)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .activityBackgroundTint(.clear)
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

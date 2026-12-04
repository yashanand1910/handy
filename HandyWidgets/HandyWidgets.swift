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

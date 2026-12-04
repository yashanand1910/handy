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
            LockScreenView(host: context.attributes.host, state: context.state)
                .padding()
                .activityBackgroundTint(Color(red: 0.23, green: 0.29, blue: 0.39).opacity(0.9))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.host, systemImage: "smallcircle.filled.circle").font(.caption)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Counts(state: s).font(.caption)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Detail(state: s)
                }
            } compactLeading: {
                Image(systemName: s.waiting > 0 ? "hand.raised" : "smallcircle.filled.circle")
                    .foregroundStyle(s.waiting > 0 ? .orange : .secondary)
            } compactTrailing: {
                Text("\(s.working + s.waiting + s.finished)").foregroundStyle(.secondary)
            } minimal: {
                Image(systemName: s.waiting > 0 ? "hand.raised" : "smallcircle.filled.circle")
                    .foregroundStyle(s.waiting > 0 ? .orange : .secondary)
            }
        }
    }
}

struct LockScreenView: View {
    let host: String
    let state: AgentsAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(host).font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.7))
                Spacer()
                Counts(state: state).font(.caption)
            }
            Detail(state: state)
        }
        .foregroundStyle(.white)
    }
}

struct Counts: View {
    let state: AgentsAttributes.ContentState

    var body: some View {
        if state.waiting > 0 {
            Text("\(state.waiting) needs you").foregroundStyle(TaskState.attention.color)
        } else if state.working > 0 {
            Text("\(state.working) working").foregroundStyle(TaskState.active.color)
        } else if state.finished > 0 {
            Label("\(state.finished) done", systemImage: TaskState.done.symbol).foregroundStyle(TaskState.done.color)
        } else {
            Text("all quiet").foregroundStyle(.secondary)
        }
    }
}

struct Detail: View {
    let state: AgentsAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !state.title.isEmpty {
                Text(state.title).font(.subheadline.weight(.medium)).lineLimit(1)
            }
            if !state.step.isEmpty {
                Text(state.step).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if state.total > 0 {
                ProgressView(value: Double(state.done), total: Double(state.total)).tint(.white.opacity(0.6))
            }
        }
    }
}

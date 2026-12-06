import ActivityKit
import SwiftUI

/// One Live Activity per machine op (spawn, terminate, update, publish images). The app starts it when you tap; the agentd
/// running the op (driver) updates it over APNs and ends it when the op finishes. Field
/// names are the JSON keys agentd sends.
struct MachineAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var status: String // running | done | failed
        var steps: [String]
        var step: Int // the current step; steps.count once done
        var detail: String // the latest log line
        var started: Int // unix seconds
        var error: String
    }

    var id: String // the op
    var kind: String // spawn | terminate | update | image (publishing the dev images)
    var name: String // the machine spawned, terminated, updated or publishing images
    var driver: String // the machine running it (the machine itself for update and image)
}

extension MachineAttributes.ContentState {
    var running: Bool { status == "running" }
    var failed: Bool { status == "failed" }
    var total: Int { max(steps.count, 1) }

    func current(_ kind: String) -> String {
        if failed { return step < steps.count ? "Failed at \(steps[step])" : "Failed" }
        if step < steps.count { return steps[step] }
        switch kind {
        case "spawn": return "Ready"
        case "terminate": return "Terminated"
        case "image": return "Images published"
        default: return "Up to date"
        }
    }
}

/// What an op is called: "Spawning gpu-box", then "gpu-box is ready".
func machineOpTitle(kind: String, name: String, status: String) -> String {
    switch (kind, status) {
    case ("spawn", "done"): "\(name) is ready"
    case ("spawn", "failed"): "Couldn't spawn \(name)"
    case ("spawn", _): "Spawning \(name)"
    case ("update", "done"): "\(name) is up to date"
    case ("update", "failed"): "Couldn't update \(name)"
    case ("update", _): "Updating \(name)"
    case ("image", "done"): "Published images from \(name)"
    case ("image", "failed"): "Couldn't publish images from \(name)"
    case ("image", _): "Publishing images from \(name)"
    case (_, "done"): "\(name) terminated"
    case (_, "failed"): "Couldn't terminate \(name)"
    default: "Terminating \(name)"
    }
}

func machineOpSymbol(_ kind: String) -> String {
    switch kind {
    case "spawn": "server.rack"
    case "update": "arrow.down.circle"
    case "image": "shippingbox"
    default: "trash"
    }
}

/// The lock screen view of a spawn or termination, shared with the app's demo mode.
struct MachineActivityView: View {
    let attributes: MachineAttributes
    let state: MachineAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: machineOpSymbol(attributes.kind))
                Text(machineOpTitle(kind: attributes.kind, name: attributes.name, status: state.status)).lineLimit(1)
                Spacer(minLength: 8)
                OpElapsed(state: state)
            }
            .font(.caption.weight(.semibold))

            HStack(spacing: 6) {
                OpStatusIcon(state: state)
                Text(state.current(attributes.kind)).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(min(state.step + (state.running ? 1 : 0), state.total))/\(state.total)")
                    .font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary)
            }
            if state.failed, !state.error.isEmpty {
                Text(state.error).font(.caption).foregroundStyle(.red).lineLimit(2)
            } else if !state.detail.isEmpty, state.running {
                Text(state.detail).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Segments(done: state.step, total: state.total, active: state.running)
        }
    }
}

/// Time since the op started, ticking while it runs.
struct OpElapsed: View {
    let state: MachineAttributes.ContentState

    var body: some View {
        if state.running {
            Text(Date(timeIntervalSince1970: TimeInterval(state.started)), style: .timer)
                .monospacedDigit().multilineTextAlignment(.trailing).frame(maxWidth: 64, alignment: .trailing)
                .foregroundStyle(.secondary)
        }
    }
}

struct OpStatusIcon: View {
    let state: MachineAttributes.ContentState

    var body: some View {
        if state.failed {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        } else if state.running {
            Image(systemName: TaskState.active.symbol).foregroundStyle(TaskState.active.tint)
        } else {
            Image(systemName: TaskState.done.symbol).foregroundStyle(TaskState.done.tint)
        }
    }
}

/// The op's progress as a small ring, for the Dynamic Island.
struct OpRing: View {
    let state: MachineAttributes.ContentState

    var body: some View {
        if state.failed {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        } else {
            ZStack {
                Circle().stroke(.secondary.opacity(0.3), lineWidth: 2.5)
                Circle().trim(from: 0, to: CGFloat(state.step) / CGFloat(state.total))
                    .stroke(state.running ? TaskState.active.tint : TaskState.done.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
        }
    }
}

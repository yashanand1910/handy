import SwiftUI

/// The lock-screen usage widget's content (rectangular: half the row under the time): the
/// plan's limits as rings, and today's tokens. In Shared so the app's demo can show it.
struct UsageWidgetView: View {
    enum Style { case usage, rings, bars }
    let limits: [Usage.Limit]
    let today: Int?
    /// Another plan that needs you ("ChatGPT limit", "OpenRouter $1.20"): shown only then
    var alert: String? = nil
    /// usage: rings and today's tokens; rings: rings only, bigger; bars: a bar per limit
    var style = Style.usage
    var date: Date = .now
    private var ringsOnly: Bool { style == .rings }

    var body: some View {
        let ring: CGFloat = ringsOnly ? 44 : 28
        if limits.isEmpty && today == nil {
            VStack(alignment: .leading, spacing: 2) {
                Label("Handy", systemImage: "smallcircle.filled.circle").font(.caption.weight(.semibold))
                Text("Usage appears once a machine is reachable").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if style == .bars {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(limits.prefix(alert == nil ? 3 : 2), id: \.label) { l in
                    HStack(spacing: 6) {
                        Text(shortLabel(l.label)).font(.system(size: 11, weight: .medium)).lineLimit(1)
                            .frame(width: 34, alignment: .leading)
                        ProgressView(value: min(l.percent / 100, 1)).progressViewStyle(.linear).tint(.primary)
                        Text(l.resets.map { roughlyUntil($0, at: date) } ?? "\(Int(l.percent.rounded()))%").font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .lineLimit(1).fixedSize()
                    }
                }
                if let alert {
                    Label(alert, systemImage: "exclamationmark.circle.fill").font(.system(size: 11, weight: .semibold)).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .center, spacing: ringsOnly ? 0 : 4) {
                ForEach(limits.prefix(3), id: \.label) { l in
                    VStack(spacing: 2) {
                        ZStack {
                            Circle().stroke(.secondary.opacity(0.35), lineWidth: ringsOnly ? 4.5 : 3)
                            Circle().trim(from: 0, to: min(l.percent / 100, 1))
                                .stroke(.primary, style: StrokeStyle(lineWidth: ringsOnly ? 4.5 : 3, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Text("\(Int(l.percent.rounded()))")
                                .font(.system(size: ringsOnly ? 16 : 11, weight: .semibold).monospacedDigit())
                                .minimumScaleFactor(0.7)
                        }
                        .frame(width: ring, height: ring)
                        Text(shortLabel(l.label)).font(.system(size: ringsOnly ? 11 : 9, weight: .medium)).lineLimit(1)
                    }
                    .frame(width: ringsOnly ? nil : 32)
                    .frame(maxWidth: ringsOnly ? .infinity : nil)
                }
                if !ringsOnly { Spacer(minLength: 0) }
                if let today, !ringsOnly {
                    VStack(alignment: .trailing, spacing: 0) {
                        // Never wraps: the rings give way first
                        Text(tokens(today)).font(.system(size: 15, weight: .semibold).monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.6)
                        Text("today").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                        if let alert {
                            Label(alert, systemImage: "exclamationmark.circle.fill").labelStyle(.titleOnly)
                                .font(.system(size: 9, weight: .bold)).lineLimit(1)
                        }
                    }
                    .fixedSize()
                    .layoutPriority(1)
                }
            }
        }
    }
}

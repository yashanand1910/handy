import SwiftUI

/// The lock-screen usage widget's content (rectangular: half the row under the time): the
/// plan's limits as rings, and today's tokens. In Shared so the app's demo can show it.
struct UsageWidgetView: View {
    let limits: [Usage.Limit]
    let today: Int?

    var body: some View {
        if limits.isEmpty && today == nil {
            VStack(alignment: .leading, spacing: 2) {
                Label("Handy", systemImage: "smallcircle.filled.circle").font(.caption.weight(.semibold))
                Text("Usage appears once a machine is reachable").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .center, spacing: 7) {
                ForEach(limits.prefix(3), id: \.label) { l in
                    VStack(spacing: 2) {
                        ZStack {
                            Circle().stroke(.secondary.opacity(0.35), lineWidth: 3)
                            Circle().trim(from: 0, to: min(l.percent / 100, 1))
                                .stroke(.primary, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Text("\(Int(l.percent.rounded()))")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .minimumScaleFactor(0.7)
                        }
                        .frame(width: 30, height: 30)
                        Text(shortLabel(l.label)).font(.system(size: 9, weight: .medium)).lineLimit(1)
                    }
                    .frame(maxWidth: 34)
                }
                Spacer(minLength: 0)
                if let today {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(tokens(today)).font(.system(size: 15, weight: .semibold).monospacedDigit())
                        Text("today").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

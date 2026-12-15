import SwiftUI

/// A machine in full: how the connection is doing, its hardware and, on EC2, the instance and
/// what it has cost so far. Opened from the subtle info button next to a machine's status.
struct MachineInfoView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let host: Host

    private var info: MachineInfo? { store.infos[host.name] }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    connection()
                    if let s = store.setups[host.name], !s.suggestions.isEmpty { SetupSection(suggestions: s.suggestions) }
                    if let load = store.loads[host.name], store.link(host) == .online { usage(load) }
                    if let info {
                        machine(info)
                        if let ec2 = info.ec2 { instance(ec2).id("instance") }
                    }
                }
                .task { // CI: the Instance section
                    guard Demo.screen == "machineinstance" else { return }
                    try? await Task.sleep(for: .seconds(0.5))
                    proxy.scrollTo("instance", anchor: .top)
                }
            }
            .navigationTitle(host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .animation(motion, value: info)
            .animation(motion, value: store.loads[host.name])
        }
        .presentationDetents([.medium, .large])
    }

    private func connection() -> some View {
        let link = store.link(host)
        return Section("Connection") {
            LabeledContent("Status") {
                HStack(spacing: 5) {
                    Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(store.dot(host))
                    Text(link.label).contentTransition(.interpolate)
                }
            }
            if let ms = store.latency(host), link == .online {
                LabeledContent("Latency") { LatencyText(ms: ms, slow: store.slow(host)) }
            }
            LabeledContent("Network", value: networkText)
            if let edge = store.edges[host.name] {
                LabeledContent("Cloudflare edge", value: edge)
            }
            if let since = store.connectedSince[host.name], link == .online {
                LabeledContent("Connected for") { elapsed(since) }
            } else if let heard = store.lastHeard(host) {
                LabeledContent("Last heard") { elapsed(heard, suffix: " ago") }
            }
            LabeledContent("URL", value: host.url.replacingOccurrences(of: "https://", with: ""))
            if let ip = info?.ip, !ip.isEmpty {
                LabeledContent("Public IP") { Text(ip).monospacedDigit().textSelection(.enabled) }
            }
        }
    }

    /// What it's using right now, each with its bar; with the totals once /info is in.
    private func usage(_ load: Load) -> some View {
        Section("Usage") {
            UsageRow(label: "CPU", pct: load.cpu, detail: info.map { "\($0.cpus) cores" })
            ForEach(Array(load.gpus.enumerated()), id: \.offset) { i, gpu in
                let total = info?.gpus.indices.contains(i) == true ? info?.gpus[i].mem : nil
                UsageRow(label: load.gpus.count > 1 ? "GPU \(i + 1)" : "GPU", pct: gpu.util, detail: nil)
                UsageRow(label: load.gpus.count > 1 ? "GPU \(i + 1) memory" : "GPU memory", pct: gpu.mem,
                         detail: total.map { "\(gb($0 * Double(gpu.mem) / 100)) of \(gb($0))" })
            }
            UsageRow(label: "Memory", pct: load.mem, detail: info.map { "\(gb($0.mem * Double(load.mem) / 100)) of \(gb($0.mem))" })
            UsageRow(label: "Disk", pct: load.disk, detail: info.map { "\(gb($0.disk - $0.diskFree)) of \(gb($0.disk))" })
        }
    }

    private func machine(_ info: MachineInfo) -> some View {
        Section("Machine") {
            let model = info.cpuModel.replacingOccurrences(of: "(R)", with: "").replacingOccurrences(of: "(TM)", with: "")
            LabeledContent("CPU", value: "\(info.cpus) × \(model.isEmpty ? info.arch : model)")
            ForEach(Array(info.gpus.enumerated()), id: \.offset) { _, gpu in
                LabeledContent("GPU", value: "\(MachineInfo.short(gpu.name)) · \(gb(gpu.mem))")
            }
            LabeledContent("Memory", value: gb(info.mem))
            LabeledContent("Disk", value: "\(gb(info.diskFree)) free of \(gb(info.disk))")
            LabeledContent("OS", value: info.os.isEmpty ? info.kernel : "\(info.os) · \(info.kernel)")
            // Its dotfiles against origin: what Update would bring in, what it hasn't pushed
            if let config = store.states[host.name]?.config, store.link(host) == .online {
                LabeledContent("Config", value: config.detail)
            }
            let boot = (store.infoAt[host.name] ?? .now).addingTimeInterval(-Double(info.uptime))
            LabeledContent("Up for") { elapsed(boot) }
        }
    }

    private func instance(_ ec2: MachineInfo.EC2) -> some View {
        Section("Instance") {
            LabeledContent("Type", value: ec2.type)
            LabeledContent("Region", value: "\(ec2.region) · \(ec2.zone)")
            LabeledContent("Instance", value: ec2.id)
            if ec2.price > 0 {
                LabeledContent("Price", value: String(format: "$%.2f/hr", ec2.price))
            }
            if let launched = Usage.date(ec2.launched) {
                LabeledContent("Running for") { elapsed(launched) }
                if ec2.price > 0 {
                    LabeledContent("Cost so far") {
                        // No faster than the displayed price can change by a cent.
                        TimelineView(.periodic(from: .now, by: max(1, 36 / ec2.price))) { context in
                            Text(String(format: "$%.2f", ec2.price * context.date.timeIntervalSince(launched) / 3600))
                                .contentTransition(.numericText())
                        }
                    }
                }
            }
        }
    }

    private var networkText: String {
        var parts = [store.network.kind]
        if store.network.lowData { parts.append("Low Data") }
        if store.network.expensive && store.network.kind != "Cellular" { parts.append("metered") }
        return parts.joined(separator: " · ")
    }

    private func gb(_ v: Double) -> String { v >= 100 ? "\(Int(v.rounded())) GB" : String(format: "%.1f GB", v) }

    /// Only the value ticks. Long durations don't display seconds.
    private func elapsed(_ start: Date, suffix: String = "") -> some View {
        TimelineView(.periodic(from: .now, by: start.timeIntervalSinceNow <= -3600 ? 60 : 1)) { context in
            Text(duration(context.date.timeIntervalSince(start)) + suffix).monospacedDigit()
        }
    }

    /// "3d 4h", "2h 12m", "5m 3s", "12s"
    private func duration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        let (d, h, m) = (s / 86400, s % 86400 / 3600, s % 3600 / 60)
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(s % 60)s" }
        return "\(s)s"
    }
}

/// "42 ms", counting smoothly as it changes; orange when slow.
struct LatencyText: View {
    let ms: Int
    var slow = false

    var body: some View {
        Text("\(ms) ms")
            .monospacedDigit()
            .foregroundStyle(slow ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .contentTransition(.numericText(value: Double(ms)))
            .animation(motion, value: ms)
    }
}

/// The subtle way into a machine's details, with its load at a glance beside it.
struct MachineInfoButton: View {
    @Environment(Store.self) private var store
    let host: Host
    @Binding var showing: Host?

    var body: some View {
        Button {
            showing = host
        } label: {
            HStack(spacing: 6) {
                if let load = store.loads[host.name], store.link(host) == .online {
                    LoadBars(load: load).transition(.opacity)
                }
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(host.name) details")
    }
}

/// The colour of a share in use: green, orange from 60%, red from 85%.
func loadColor(_ pct: Int) -> Color { pct >= 85 ? .red : pct >= 60 ? .orange : .green }

/// A machine's load in a glance: a short bar each for CPU, GPU (the busiest one), memory and
/// disk, always in that order, filling from the bottom in its colour.
struct LoadBars: View {
    let load: Load

    var body: some View {
        HStack(spacing: 2.5) {
            bar(load.cpu)
            if let gpu = load.gpus.map(\.util).max() { bar(gpu) }
            bar(load.mem)
            bar(load.disk)
        }
        .animation(motion, value: load)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["CPU \(load.cpu)%", load.gpus.map(\.util).max().map { "GPU \($0)%" }, "memory \(load.mem)%", "disk \(load.disk)%"]
            .compactMap { $0 }.joined(separator: ", "))
    }

    private func bar(_ pct: Int) -> some View {
        Capsule().fill(.quaternary)
            .frame(width: 3.5, height: 12)
            .overlay(alignment: .bottom) {
                Capsule().fill(loadColor(pct)).frame(height: max(2, 12 * CGFloat(pct) / 100))
            }
    }
}

/// One line of the details' Usage: its bar, then the share and what it comes to.
struct UsageRow: View {
    let label: String
    let pct: Int
    let detail: String?

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                if let detail { Text(detail).font(.footnote) }
                Capsule().fill(.quaternary)
                    .frame(width: 64, height: 6)
                    .overlay(alignment: .leading) {
                        Capsule().fill(loadColor(pct)).frame(width: max(6, 64 * CGFloat(pct) / 100))
                    }
                Text("\(pct)%").monospacedDigit().frame(minWidth: 36, alignment: .trailing)
                    .contentTransition(.numericText(value: Double(pct)))
            }
        }
    }
}

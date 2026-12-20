import SwiftUI

/// New machine: an EC2 instance of your choice, bootstrapped until it shows up here like the
/// others. Any online machine runs it; its progress is on Home and on the Live Activity.
struct NewMachineView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var region = "us-east-1"
    @State private var regions: [String] = ["us-east-1"]
    @State private var category = "gpu"
    @State private var types: [InstanceType] = []
    @State private var loading = false
    @State private var selected: InstanceType? = nil
    @State private var disk = 500
    @State private var search = ""
    @State private var spawning = false
    @State private var error: String? = nil

    private var nameError: String? {
        if name.isEmpty { return nil }
        if name.count > 32 || name.range(of: "^[a-z0-9-]+$", options: .regularExpression) == nil {
            return "Lowercase letters, digits and dashes"
        }
        if store.host(named: name) != nil { return "\(name) already exists" }
        return nil
    }

    private var shown: [InstanceType] {
        let q = search.lowercased()
        return types.filter { $0.category == category && (q.isEmpty || $0.type.contains(q) || $0.gpu.lowercased().contains(q)) }
    }

    /// The new machine's tunnel host, on the domain your other machines use.
    private var urlHint: String {
        let label = "handy-\(name.isEmpty ? "<name>" : name)"
        let domain = store.hosts.lazy
            .compactMap { URL(string: $0.url)?.host() }
            .first { $0.hasPrefix("handy-") && $0.contains(".") }
            .map { $0.split(separator: ".").dropFirst().joined(separator: ".") }
        if let domain { return "Its URL becomes \(label).\(domain)" }
        return "Its URL becomes \(label) on your domain"
    }

    private var ready: Bool { !name.isEmpty && nameError == nil && selected != nil && !spawning }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: name) { name = name.lowercased() }
                } footer: {
                    if let nameError {
                        Text(nameError).foregroundStyle(.red)
                    } else {
                        Text(urlHint)
                    }
                }
                Section {
                    Picker("Region", selection: $region) {
                        ForEach(regions, id: \.self) { Text($0) }
                    }
                    Stepper(value: $disk, in: 100...16000, step: 100) {
                        LabeledContent("Disk", value: "\(disk) GB")
                    }
                }
                Section {
                    Picker("Kind", selection: $category) {
                        Text("CPU").tag("cpu")
                        Text("GPU").tag("gpu")
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    if loading && types.isEmpty {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    }
                    ForEach(shown) { t in
                        Button { selected = t } label: { TypeRow(type: t, selected: selected == t) }
                            .buttonStyle(.plain)
                    }
                } header: {
                    Text("Instance type")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Types or GPUs")
            .navigationTitle("New machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: spawn) {
                    HStack {
                        if spawning { ProgressView() }
                        Text(spawnLabel).fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .disabled(!ready)
                .edgeMargin()
                .padding(.bottom, gutter)
            }
            .task { await loadRegions() }
            .task(id: region) { await loadTypes() }
        }
    }

    private var spawnLabel: String {
        guard let s = selected else { return "Pick an instance type" }
        return s.price > 0 ? "Spawn \(s.type) · \(dollars(s.price))/hr" : "Spawn \(s.type)"
    }

    private func loadRegions() async {
        if Demo.screen != nil {
            regions = ["us-east-1", "us-east-2", "us-west-2", "eu-west-1"]
            return
        }
        guard let host = store.driver(), let list = try? await API(host: host).regions(), !list.isEmpty else { return }
        regions = list.sorted()
        if !regions.contains(region) { region = regions[0] }
    }

    private func loadTypes() async {
        if Demo.screen != nil {
            types = Demo.types
            name = "gpu-box"
            selected = Demo.types.first { $0.type == "g6e.xlarge" }
            return
        }
        loading = true
        defer { loading = false }
        types = []
        selected = nil
        guard let host = store.driver() else { error = "No machine is online"; return }
        do {
            types = try await API(host: host).instanceTypes(region: region)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func spawn() {
        guard let t = selected else { return }
        spawning = true
        Task {
            do {
                try await store.spawn(name: name, region: region, type: t.type, disk: disk)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            spawning = false
        }
    }
}

func dollars(_ v: Double) -> String { v < 10 ? String(format: "$%.2f", v) : String(format: "$%.1f", v) }

private struct TypeRow: View {
    let type: InstanceType
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            VStack(alignment: .leading, spacing: 2) {
                Text(type.type).font(.body.monospaced())
                Text(specs).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if type.price > 0 {
                Text("\(dollars(type.price))/hr").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    private var specs: String {
        var s = "\(type.vcpu) vCPU · \(gb(type.mem)) GB"
        if type.gpus > 0 {
            s += " · \(type.gpus)× \(type.gpu)"
            if type.gpuMem > 0 { s += " \(gb(type.gpuMem)) GB" }
        }
        return s
    }

    private func gb(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
}

/// An op's steps, the row under its card while open.
struct OpSteps: View {
    let op: Op

    var body: some View {
        Timeline(items: op.steps.enumerated().map { i, step in
            TimelineItem(id: "\(i)", text: step, state: i < op.step ? .done : i == op.step && op.running ? .active
                         : i == op.step && op.status == "failed" ? .attention : .pending,
                         took: i < op.step ? op.took(i) : nil,
                         since: i == op.step && op.running ? op.times.flatMap { i < $0.count && $0[i] > 0 ? $0[i] : nil } : nil)
        }, spacing: 6)
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A spawn or termination on Home: where it's at, step by step.
struct OpCard: View {
    @Environment(Store.self) private var store
    let item: Store.HostOp
    /// Its steps show as a row of their own below it (OpSteps), see AgentsView
    @Binding var expanded: Bool

    private var op: Op { item.op }
    private var state: MachineAttributes.ContentState {
        .init(status: op.status, steps: op.steps, step: op.step, detail: op.detail, started: op.started, error: op.error)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: machineOpSymbol(op.kind)).foregroundStyle(.secondary)
                Text(machineOpTitle(kind: op.kind, name: op.name, status: op.status)).font(.body.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 8)
                if op.running {
                    OpElapsed(state: state).font(.caption)
                } else {
                    Button("Dismiss") { store.dismiss(item) }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                }
            }
            if !details.isEmpty {
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                OpStatusIcon(state: state)
                Text(state.current(op.kind)).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(min(op.step + (op.running ? 1 : 0), state.total))/\(state.total)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            .font(.subheadline)
            if op.status == "failed", !op.error.isEmpty {
                Text(op.error).font(.caption).foregroundStyle(.red)
            } else if op.running {
                // Always two lines tall, so the card keeps its size as the detail changes
                Text(op.detail).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .contentTransition(.interpolate)
            }
            Segments(done: op.step, total: state.total, active: op.running)
            // A List animates a row resizing badly (the card slid down and back over its own
            // steps), but inserting a row well: the steps are a row of their own
            Button {
                withAnimation(motion) { expanded.toggle() }
            } label: {
                HStack {
                    Text("Steps")
                    Spacer()
                    Image(systemName: "chevron.right").rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.caption.weight(.medium))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
        // Progress moves, it doesn't jump
        .animation(motion, value: op.step)
        .animation(motion, value: op.status)
        .animation(motion, value: op.detail)
        .task { await demoMotion() }
    }

    /// `-demo opmotion`, in slow motion for CI's frames: the running op's steps open and close,
    /// after the finished one is dismissed.
    private func demoMotion() async {
        guard Demo.screen == "opmotion" else { return }
        if !op.running {
            try? await Task.sleep(for: .seconds(1.5))
            store.dismiss(item)
        } else if op.kind == "spawn" {
            try? await Task.sleep(for: .seconds(5))
            withAnimation(motion) { expanded = true }
            try? await Task.sleep(for: .seconds(4))
            withAnimation(motion) { expanded = false }
        }
    }

    private var details: String {
        var parts = [op.type, op.region].filter { !$0.isEmpty }
        if op.kind == "spawn", op.disk > 0 { parts.append("\(op.disk) GB") }
        if item.host.name != op.name { parts.append("on \(item.host.name)") }
        return parts.joined(separator: " · ")
    }
}

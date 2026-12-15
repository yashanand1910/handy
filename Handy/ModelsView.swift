import Charts
import SwiftUI

/// What the Models screen opens on: a model's page, or a comparison.
enum ModelsFocus: Hashable {
    case detail(String)
    case compare([String])
}

/// Every model a session can run, ranked by a benchmark you choose. Tap one for its page;
/// Compare picks up to four to see side by side. As a picker (pick set), a tap chooses it.
struct ModelsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    var pick: Binding<String>? = nil
    var focus: ModelsFocus? = nil
    /// Picking for a chat: the model it's on (or that was refused), whose likes go first
    var similarTo: String? = nil
    @AppStorage("modelRank") private var rank = "intelligence"
    @State private var query = ""
    @State private var comparing = false
    @State private var chosen: [String] = []
    @State private var path: [ModelsFocus] = []

    private var catalog: Catalog? { store.catalog }

    var body: some View {
        NavigationStack(path: $path) {
            list
                .navigationTitle(pick == nil ? "Models" : "Choose a model")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: ModelsFocus.self) { f in
                    switch f {
                    case .detail(let id):
                        if let m = store.model(id) {
                            ModelDetail(model: m, choose: pick.map { p in { p.wrappedValue = $0; dismiss() } })
                        }
                    case .compare(let ids):
                        CompareView(ids: ids)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        rankMenu
                        Button(comparing ? "Cancel" : "Compare") {
                            withAnimation(motion) {
                                comparing.toggle()
                                chosen = []
                            }
                        }
                    }
                }
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Models or labs")
                .safeAreaInset(edge: .bottom) {
                    if comparing {
                        Button {
                            path.append(.compare(chosen))
                        } label: {
                            Text(chosen.count < 2 ? "Pick 2 to 4 models" : "Compare \(chosen.count)")
                                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(chosen.count < 2)
                        .edgeMargin().padding(.bottom, gutter)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
        }
        .environment(\.machine, store.hosts.first(where: \.online)) // the labs' icons
        .task {
            if let focus { path = [focus] }
            await store.loadCatalog()
        }
    }

    private var bench: Catalog.Bench? { catalog?.benches.first { $0.key == rank } }

    /// The models, best first by the chosen ranking; unscored ones last.
    private var ranked: (scored: [Catalog.Entry], rest: [Catalog.Entry]) {
        let all = (catalog?.models ?? []).filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.lab.localizedCaseInsensitiveContains(query)
        }
        switch rank {
        case "price":
            return (all.sorted { $0.blendedPrice < $1.blendedPrice }, [])
        case "newest":
            return (all.sorted { $0.released > $1.released }, [])
        default:
            let scored = all.filter { $0.scores[rank] != nil }.sorted { $0.scores[rank]! > $1.scores[rank]! }
            return (scored, all.filter { $0.scores[rank] == nil })
        }
    }

    @ViewBuilder private var list: some View {
        if let catalog, !catalog.models.isEmpty {
            let r = ranked
            List {
                // Like the model it's on: the ones to switch to, before the whole ranking
                if let similarTo, let current = store.model(similarTo), query.isEmpty && !comparing {
                    let similar = catalog.similar(to: similarTo, without: store.fullPlans)
                    if !similar.isEmpty {
                        Section {
                            ForEach(similar) { row($0) }
                        } header: {
                            Text("Similar to \(current.name)").textCase(nil)
                        } footer: {
                            Text("Closest on Intelligence, Terminal-Bench and Agent Arena, on plans with room now; a weaker model, a smaller context or a much higher price counts against it.")
                        }
                    }
                }
                if pick != nil && query.isEmpty && !comparing {
                    Section {
                        row(nil)
                    } footer: {
                        Text("Claude Code's own choice, on your Claude plan.")
                    }
                }
                Section {
                    ForEach(Array(r.scored.enumerated()), id: \.element.id) { i, m in
                        row(m, place: rank == "price" || rank == "newest" ? nil : i + 1)
                    }
                } header: {
                    if let bench { Text(bench.detail).textCase(nil) }
                }
                if !r.rest.isEmpty {
                    Section("Not on \(bench?.name ?? "this list") yet") {
                        ForEach(r.rest) { row($0) }
                    }
                }
                Section {
                } footer: {
                    Sources(benches: catalog.benches, updated: catalog.updated)
                }
            }
            .listStyle(.insetGrouped)
            .animation(motion, value: rank)
            .animation(motion, value: comparing)
        } else {
            ContentUnavailableView {
                ProgressView()
            } description: {
                Text("Loading models from your machines")
            }
        }
    }

    /// A model's row; nil is Claude Code's default.
    @ViewBuilder private func row(_ m: Catalog.Entry?, place: Int? = nil) -> some View {
        Button {
            if comparing, let m {
                withAnimation(motion) {
                    if let i = chosen.firstIndex(of: m.id) { chosen.remove(at: i) } else if chosen.count < 4 { chosen.append(m.id) }
                }
            } else if let pick {
                pick.wrappedValue = m?.id ?? "default"
                dismiss()
            } else if let m {
                path.append(.detail(m.id))
            }
        } label: {
            HStack(spacing: 12) {
                if comparing {
                    Image(systemName: m.map { chosen.contains($0.id) } == true ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(m.map { chosen.contains($0.id) } == true ? Color.accentColor : .secondary)
                        .transition(.scale.combined(with: .opacity))
                }
                if let m {
                    ModelRow(model: m, bench: bench, place: place, rank: rank)
                } else {
                    Image(systemName: "sparkle").font(.title3).frame(width: 30)
                    Text("Default").font(.body.weight(.medium))
                    Spacer()
                }
                if pick?.wrappedValue == (m?.id ?? "default") && !comparing {
                    Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let m, pick != nil {
                Button("Details", systemImage: "info.circle") { path.append(.detail(m.id)) }
            }
        }
    }

    private var rankMenu: some View {
        Menu {
            Picker("Rank by", selection: $rank) {
                ForEach(catalog?.benches ?? []) { Text($0.name).tag($0.key) }
                Text("Price").tag("price")
                Text("Newest").tag("newest")
            }
        } label: {
            Label("Rank by", systemImage: "arrow.up.arrow.down")
        }
    }
}

extension Catalog {
    /// The benchmarks "similar" weighs, and how much: overall ability most, then the two that
    /// measure work like a session's (agentic coding in a terminal, coding-agent preference)
    static let likeness: [(bench: String, weight: Double)] = [("intelligence", 1), ("terminal", 0.7), ("agent", 0.5)]

    /// The models most like `id`, closest first: the ones to switch to when it's stopped by a
    /// limit or you want another lab's take, without getting a much weaker (or much pricier)
    /// model by accident. Leaves out `plans` (ones with no room right now) and models with no
    /// score in common to compare by.
    ///
    /// Closeness is the gap on each shared benchmark, as a share of that benchmark's whole
    /// range (so Elo and percentages weigh alike), weighted by `likeness`. A weaker model's gap
    /// counts half again (a step down hurts more than a step up), and on top:
    /// - a smaller context window: it may not hold the conversation
    /// - paid by credit at over 1.5× the price: more the pricier it is
    /// - your plans (no extra cost) and the same lab (same habits) edge ahead on a near tie
    func similar(to id: String, without plans: Set<String> = [], limit: Int = 4) -> [Entry] {
        guard let current = models.first(where: { $0.id == id }) else { return [] }
        var range: [String: Double] = [:]
        for (bench, _) in Self.likeness {
            let all = models.compactMap { $0.scores[bench] }
            if let low = all.min(), let high = all.max(), high > low { range[bench] = high - low }
        }
        func distance(_ m: Entry) -> Double? {
            var sum = 0.0, weights = 0.0
            for (bench, weight) in Self.likeness {
                guard let mine = current.scores[bench], let theirs = m.scores[bench], let r = range[bench] else { continue }
                let gap = (theirs - mine) / r
                sum += weight * abs(gap) * (gap < 0 ? 1.5 : 1)
                weights += weight
            }
            guard weights > 0 else { return nil }
            var d = sum / weights
            if m.context < current.context { d += 0.1 }
            if !m.onPlan, current.blendedPrice > 0, m.blendedPrice > current.blendedPrice * 1.5 {
                d += 0.05 * log2(m.blendedPrice / current.blendedPrice)
            }
            if m.onPlan { d -= 0.02 }
            if m.lab == current.lab { d -= 0.02 }
            return d
        }
        return models.filter { $0.id != id && !plans.contains($0.plan) }
            .compactMap { m in distance(m).map { (m, $0) } }
            .sorted { $0.1 < $1.1 }
            .prefix(limit)
            .map(\.0)
    }
}

extension Catalog.Entry {
    /// How it compares, in a line: who pays, and its Intelligence against the current model's
    /// ("ChatGPT plan · Intelligence 64, 1 below")
    func note(vs current: Catalog.Entry?) -> String {
        var parts = [onPlan ? payer : priceLine + " per M"]
        if let mine = scores["intelligence"] {
            var line = "Intelligence \(Int(mine.rounded()))"
            if let theirs = current?.scores["intelligence"] {
                let gap = Int((mine - theirs).rounded())
                line += gap == 0 ? ", the same" : gap > 0 ? ", \(gap) above" : ", \(-gap) below"
            }
            parts.append(line)
        }
        return parts.joined(separator: " · ")
    }

    /// A typical session's mix of input and output, per million tokens
    var blendedPrice: Double { (3 * priceIn + priceOut) / 4 }

    /// "$4 / $20" per million tokens, or the plan that pays for it
    var priceLine: String { onPlan ? payer : "\(Self.dollars(priceIn)) / \(Self.dollars(priceOut))" }

    static func dollars(_ v: Double) -> String { v < 1 ? String(format: "$%.2f", v) : String(format: "$%g", (v * 100).rounded() / 100) }

    var contextLine: String { context >= 1_000_000 ? "\(context / 1_000_000)M" : "\(context / 1000)K" }

    /// Where it ranks on a benchmark among every model with that score: (place, out of)
    func place(_ bench: String, in all: [Catalog.Entry]) -> (Int, Int)? {
        guard let v = scores[bench] else { return nil }
        let scored = all.compactMap { $0.scores[bench] }
        return (scored.filter { $0 > v }.count + 1, scored.count)
    }

    /// How it stands out: its top-10 places, best first ("#1 on Terminal-Bench · #3 on Intelligence")
    func standout(in all: [Catalog.Entry], benches: [Catalog.Bench]) -> String {
        benches.filter { $0.key != "speed" }
            .compactMap { b in place(b.key, in: all).flatMap { $0.0 <= 10 ? ($0.0, b.name) : nil } }
            .sorted { $0.0 < $1.0 }
            .map { "#\($0.0) on \($0.1)" }
            .joined(separator: " · ")
    }
}

extension Catalog.Bench {
    func format(_ v: Double) -> String {
        let n = abs(v) >= 100 || v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.1f", v)
        return n + unit
    }
}

/// A model in a list: its lab's icon, name, how it's paid and its score.
struct ModelRow: View {
    let model: Catalog.Entry
    var bench: Catalog.Bench?
    var place: Int?
    var rank = "intelligence"

    var body: some View {
        HStack(spacing: 12) {
            LabIcon(model: model, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.name).font(.body.weight(.medium)).lineLimit(1)
                    if model.isNew { NewTag() }
                }
                Text([model.lab, model.priceLine, model.contextLine].joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            trailing
        }
    }

    @ViewBuilder private var trailing: some View {
        switch rank {
        case "price":
            Text(model.onPlan ? "Plan" : Catalog.Entry.dollars(model.blendedPrice)).font(.callout.monospacedDigit().weight(.semibold))
        case "newest":
            Text(model.releasedAt, format: .dateTime.month(.abbreviated).day()).font(.callout).foregroundStyle(.secondary)
        default:
            if let bench, let v = model.scores[bench.key] {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(bench.format(v)).font(.callout.monospacedDigit().weight(.semibold))
                    if let place { Text("#\(place)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

struct NewTag: View {
    var body: some View {
        Text("New").font(.caption2.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(Color.orange, in: Capsule())
    }
}

/// A lab's icon (its site's), else its initial.
struct LabIcon: View {
    let model: Catalog.Entry
    var size: CGFloat = 30

    var body: some View {
        if let site = model.site {
            Favicon(host: site, size: size)
        } else {
            Text(model.lab.prefix(1)).font(.system(size: size * 0.5, weight: .semibold))
                .frame(width: size, height: size)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        }
    }
}

/// Where the scores come from (Artificial Analysis asks to be credited), and how fresh they are.
struct Sources: View {
    let benches: [Catalog.Bench]
    let updated: Double

    var body: some View {
        let sources = benches.reduce(into: [(String, String)]()) { out, b in
            if !out.contains(where: { $0.0 == b.source }) { out.append((b.source, b.url)) }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text(.init("Data: " + sources.map { "[\($0.0)](\($0.1))" }.joined(separator: ", ") + ", via your machines."))
            Text("Updated \(Date(timeIntervalSince1970: updated), format: .relative(presentation: .named)).")
        }
        .font(.caption)
    }
}

/// One model's page: every score with its place, then price, size and speed.
struct ModelDetail: View {
    @Environment(Store.self) private var store
    let model: Catalog.Entry
    /// Set when picking: chooses the model and closes the picker
    var choose: ((String) -> Void)? = nil

    private var all: [Catalog.Entry] { store.catalog?.models ?? [] }
    private var benches: [Catalog.Bench] { store.catalog?.benches ?? [] }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    LabIcon(model: model, size: 60)
                    VStack(spacing: 4) {
                        Text(model.name).font(.title2.weight(.semibold))
                        HStack(spacing: 6) {
                            Text(model.lab)
                            if model.isNew { NewTag() }
                            if model.open == true { Text("· Open weights") }
                        }
                        .font(.subheadline).foregroundStyle(.secondary)
                    }
                    let why = model.standout(in: all, benches: benches)
                    if !why.isEmpty {
                        Text(why).font(.footnote.weight(.medium)).multilineTextAlignment(.center)
                    }
                    Button {
                        if let choose { choose(model.id) } else { store.tryModel(model.id) }
                    } label: {
                        Text(choose == nil ? "Start a session with it" : "Use this model")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            Section("Scores") {
                ForEach(benches.filter { model.scores[$0.key] != nil }) { b in
                    ScoreRow(bench: b, value: model.scores[b.key]!, variant: model.variants?[b.key],
                             place: model.place(b.key, in: all), best: all.compactMap { $0.scores[b.key] }.max() ?? 1,
                             low: all.compactMap { $0.scores[b.key] }.min() ?? 0)
                }
            }
            Section("Price and size") {
                LabeledContent("Input", value: Catalog.Entry.dollars(model.priceIn) + " per M tokens")
                LabeledContent("Output", value: Catalog.Entry.dollars(model.priceOut) + " per M tokens")
                LabeledContent("Paid by", value: model.payer)
                LabeledContent("Context", value: model.contextLine + " tokens")
                LabeledContent("Released") { Text(model.releasedAt, format: .dateTime.day().month().year()) }
            }
            Section("Compare with") {
                ForEach(rivals) { r in
                    NavigationLink(value: ModelsFocus.compare([model.id, r.id])) {
                        ModelRow(model: r, bench: benches.first { $0.key == "intelligence" }, rank: "intelligence")
                    }
                }
            }
            if let c = store.catalog {
                Section {
                } footer: {
                    Sources(benches: c.benches, updated: c.updated)
                }
            }
        }
        .navigationTitle(model.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The models worth comparing it with: the best ones, and its lab's others
    private var rivals: [Catalog.Entry] {
        let top = all.filter { $0.id != model.id }.prefix(5)
        let lab = all.filter { $0.id != model.id && $0.lab == model.lab && !top.contains($0) }.prefix(2)
        return Array(top) + Array(lab)
    }
}

/// A score, how it places, and a bar of where it sits between the lowest and the best.
struct ScoreRow: View {
    let bench: Catalog.Bench
    let value: Double
    let variant: String?
    let place: (Int, Int)?
    let best: Double
    let low: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(bench.name).font(.body.weight(.medium))
                Spacer()
                Text(bench.format(value)).font(.body.monospacedDigit().weight(.semibold))
            }
            Gauge(value: max(0, min(1, (value - low) / max(best - low, 0.0001)))) {
            }
            .gaugeStyle(.accessoryLinearCapacity)
            .tint(place.map { $0.0 <= 3 ? Color.green : $0.0 <= 10 ? Color.accentColor : Color.secondary } ?? .secondary)
            HStack {
                if let place { Text("#\(place.0) of \(place.1)") }
                if let variant { Text("· at \(variant) effort") }
                Spacer()
                Text(bench.source)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Up to four models side by side: a chart per benchmark (the leader marked), then price,
/// size and speed.
struct CompareView: View {
    @Environment(Store.self) private var store
    let ids: [String]

    private static let colors: [Color] = [.blue, .orange, .green, .purple]
    private var models: [Catalog.Entry] { ids.compactMap { store.model($0) } }
    private var benches: [Catalog.Bench] {
        (store.catalog?.benches ?? []).filter { b in models.contains { $0.scores[b.key] != nil } }
    }

    private func color(_ m: Catalog.Entry) -> Color { Self.colors[(models.firstIndex(of: m) ?? 0) % Self.colors.count] }

    var body: some View {
        List {
            Section {
                ForEach(models) { m in
                    HStack(spacing: 10) {
                        Circle().fill(color(m)).frame(width: 10, height: 10)
                        LabIcon(model: m, size: 22)
                        Text(m.name).font(.body.weight(.medium))
                        Spacer()
                        let wins = benches.filter { b in leader(b)?.id == m.id }.count
                        if wins > 0 {
                            Text("Leads \(wins) of \(benches.count)").font(.caption.weight(.semibold))
                                .foregroundStyle(color(m))
                        }
                    }
                }
            }
            ForEach(benches) { b in
                Section {
                    chart(b)
                } header: {
                    Text(b.name)
                } footer: {
                    Text(b.detail + " (" + b.source + ")")
                }
            }
            Section("Price and size") {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("")
                        ForEach(models) { m in Circle().fill(color(m)).frame(width: 8, height: 8).gridColumnAlignment(.trailing) }
                    }
                    fact("Input $/M") { Catalog.Entry.dollars($0.priceIn) }
                    fact("Output $/M") { Catalog.Entry.dollars($0.priceOut) }
                    fact("Paid by") { $0.onPlan ? "Plan" : "Credit" }
                    fact("Context") { $0.contextLine }
                    fact("Released") { $0.releasedAt.formatted(.dateTime.month(.abbreviated).year(.twoDigits)) }
                }
                .font(.callout)
            }
        }
        .navigationTitle("Compare")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fact(_ label: String, _ value: @escaping (Catalog.Entry) -> String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            ForEach(models) { m in Text(value(m)).monospacedDigit().gridColumnAlignment(.trailing) }
        }
    }

    private func leader(_ b: Catalog.Bench) -> Catalog.Entry? {
        models.filter { $0.scores[b.key] != nil }.max { $0.scores[b.key]! < $1.scores[b.key]! }
    }

    /// Bars from a baseline that shows the differences: zero for shares and indexes, a bit
    /// under the lowest for Elo ratings (1400 against 1500 is the whole story).
    private func chart(_ b: Catalog.Bench) -> some View {
        let values = models.compactMap { $0.scores[b.key] }
        let hi = values.max() ?? 1, lo = values.min() ?? 0
        let floor = hi > 500 ? (lo - max((hi - lo) * 0.6, 20)).rounded(.down) : min(0, lo)
        let top = leader(b)
        return Chart(models) { m in
            if let v = m.scores[b.key] {
                BarMark(xStart: .value("Base", floor), xEnd: .value(b.name, v), y: .value("Model", m.name))
                    .foregroundStyle(color(m).gradient)
                    .opacity(m.id == top?.id ? 1 : 0.55)
                    .cornerRadius(5)
                    .annotation(position: .trailing, spacing: 6) {
                        HStack(spacing: 3) {
                            if m.id == top?.id { Image(systemName: "crown.fill").font(.caption2).foregroundStyle(.yellow) }
                            Text(b.format(v)).font(.caption.monospacedDigit().weight(m.id == top?.id ? .bold : .regular))
                        }
                    }
            }
        }
        .chartXScale(domain: floor...(hi + (hi - floor) * 0.18))
        .chartXAxis(.hidden)
        .chartYAxis { AxisMarks { AxisValueLabel().font(.caption) } }
        .frame(height: CGFloat(values.count) * 34 + 8)
        .padding(.vertical, 4)
        .animation(motion, value: values)
    }
}

/// A new model near the top, on Home: what it is, how it ranks, and a way to try it.
struct ModelAlertCard: View {
    @Environment(Store.self) private var store
    let model: Catalog.Entry

    var body: some View {
        let all = store.catalog?.models ?? []
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                LabIcon(model: model, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Label("New model", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    Text(model.name).font(.headline)
                    Text(model.lab + " · " + model.standout(in: all, benches: store.catalog?.benches ?? []))
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Button("Dismiss", systemImage: "xmark") { store.dismissModel(model.id) }
                    .labelStyle(.iconOnly).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    .buttonStyle(.plain).frame(width: 28, height: 28).contentShape(Rectangle())
            }
            HStack(spacing: gutter) {
                Button { store.tryModel(model.id) } label: {
                    Text("Try it").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                Button {
                    // Against the best model you have on your plan, else the best one
                    let rival = all.first { $0.onPlan && $0.id != model.id } ?? all.first { $0.id != model.id }
                    store.modelsFocus = .compare([model.id] + (rival.map { [$0.id] } ?? []))
                    store.showModels = true
                } label: {
                    Text("Compare").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            store.modelsFocus = .detail(model.id)
            store.showModels = true
        }
    }
}

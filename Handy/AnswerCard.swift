import SwiftUI

/// Answer without typing: one question's choices as chips, in Claude's message right under
/// where it asks. Pick one (several where it says so), then send; anything typed in the reply
/// box goes along with the picks. A question with no choices wants a typed answer: it gets
/// its own field, right there.
struct AskChips: View {
    let question: Asks.Question
    /// The text above doesn't say which question these answer: its name goes on top
    let labelled: Bool
    @Binding var chosen: Set<Int>
    /// What you typed, for a question with no choices
    @Binding var answer: String

    /// Orange while it waits on you, the accent colour once answered; an offer stays quiet
    private var bar: AnyShapeStyle {
        if !chosen.isEmpty || !answer.isEmpty { return AnyShapeStyle(.tint) }
        return question.optional == true ? AnyShapeStyle(.quaternary) : AnyShapeStyle(TaskState.attention.color)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if labelled || question.multi {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if labelled { Text(question.question).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                    if question.multi { Text("pick any").font(.caption2).foregroundStyle(.tertiary) }
                }
            }
            // No choices: it wants something only you can type (a code, a name)
            if question.options.isEmpty {
                TextField("Type your answer", text: $answer, axis: .vertical)
                    .lineLimit(1...4)
                    .font(.subheadline)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            FlowLayout(spacing: 6) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { j, option in
                    let on = chosen.contains(j)
                    Button { toggle(j) } label: { Text(option).chip(on: on) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        .padding(.leading, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Like a quote's bar: these belong to the paragraph above
        .overlay(alignment: .leading) { Capsule().fill(bar).frame(width: 3) }
        .padding(.vertical, 2)
        .animation(.snappy(duration: 0.18), value: chosen)
        .animation(.snappy(duration: 0.18), value: answer.isEmpty)
        .sensoryFeedback(.selection, trigger: chosen)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(question.question)
    }

    private func toggle(_ option: Int) {
        if chosen.contains(option) {
            chosen.remove(option)
        } else if question.multi {
            chosen.insert(option)
        } else {
            chosen = [option]
        }
    }
}

extension View {
    /// The one chip for a choice you tap, wherever it is: an answer under a question, a
    /// permission's allow or reject. Filled with `tint` when it's the one picked.
    func chip(on: Bool, tint: Color = .accentColor, ink: Color = .primary) -> some View {
        font(.subheadline.weight(on ? .semibold : .regular))
            .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(ink))
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(on ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(Color(.tertiarySystemFill)),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

extension Asks {
    /// The reply your picks make: the answer alone for one question, a line per question
    /// for several.
    func reply(_ picks: [Int: Set<Int>], _ answers: [Int: String]) -> String {
        let answered = questions.enumerated().compactMap { i, q -> String? in
            let typed = (answers[i] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = ((picks[i] ?? []).sorted().compactMap { q.options.indices.contains($0) ? q.options[$0] : nil } + [typed])
                .filter { !$0.isEmpty }.joined(separator: ", ")
            if answer.isEmpty { return nil }
            if questions.count == 1 { return answer }
            return q.question.hasSuffix("?") ? "\(q.question) \(answer)" : "\(q.question): \(answer)"
        }
        return answered.joined(separator: "\n")
    }
}

/// Your answer to one question, by the words of its options (indices change when it's asked again)
struct Answer: Codable, Hashable {
    var picked: [String] = []
    var typed = ""
}

extension Asks {
    /// Your saved answers as picks for these questions: matched by the question's words and
    /// its options', so a question asked again in a later message keeps them.
    func picks(_ saved: [String: Answer]) -> [Int: Set<Int>] {
        var out: [Int: Set<Int>] = [:]
        for (i, q) in questions.enumerated() {
            let on = Set((saved[q.question]?.picked ?? []).compactMap { q.options.firstIndex(of: $0) })
            if !on.isEmpty { out[i] = on }
        }
        return out
    }

    func typed(_ saved: [String: Answer]) -> [Int: String] {
        var out: [Int: String] = [:]
        for (i, q) in questions.enumerated() {
            if let t = saved[q.question]?.typed, !t.isEmpty { out[i] = t }
        }
        return out
    }

    func saving(picks: [Int: Set<Int>], into saved: [String: Answer]) -> [String: Answer] {
        var out = saved
        for (i, q) in questions.enumerated() {
            out[q.question, default: Answer()].picked = (picks[i] ?? []).sorted().compactMap { q.options.indices.contains($0) ? q.options[$0] : nil }
            if out[q.question] == Answer() { out[q.question] = nil }
        }
        return out
    }

    func saving(typed: [Int: String], into saved: [String: Answer]) -> [String: Answer] {
        var out = saved
        for (i, q) in questions.enumerated() {
            out[q.question, default: Answer()].typed = typed[i] ?? ""
            if out[q.question] == Answer() { out[q.question] = nil }
        }
        return out
    }
}

extension Dictionary {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}

extension Asks {
    /// The questions it waits on you for (not the offers), by index.
    var required: [Int] { questions.indices.filter { questions[$0].optional != true } }

    /// Of those, the ones still open: nothing picked, or (one you type) nothing typed.
    func open(_ picks: [Int: Set<Int>], _ answers: [Int: String]) -> [Int] {
        required.filter { (picks[$0] ?? []).isEmpty && (answers[$0] ?? "").isEmpty }
    }
}

/// Claude's last message waits on your answers: how many are left and which is next, latched
/// onto the input like the task strip. Tap it and the chat goes to that question's choices.
struct AskStrip: View {
    let asks: Asks
    let picks: [Int: Set<Int>]
    /// What you typed under the questions that have no choices
    let answers: [Int: String]
    let show: (Int) -> Void

    var body: some View {
        let required = asks.required
        let open = asks.open(picks, answers)
        Button {
            if let i = open.first ?? required.first { show(i) }
        } label: {
            HStack(spacing: 10) {
                Group {
                    if open.isEmpty {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                    } else {
                        Image(systemName: "hand.raised.fill").foregroundStyle(TaskState.attention.color)
                            .symbolEffect(.wiggle, options: .repeat(.periodic(delay: 2)))
                    }
                }
                .font(.body.weight(.semibold))
                .frame(width: 22)
                .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 1) {
                    Text(open.isEmpty ? "Ready to send" : "Needs you").font(.subheadline.weight(.semibold))
                    Text(open.first.map { asks.questions[$0].question } ?? "Add a note, or send your answers")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .contentTransition(.interpolate)
                }
                Spacer(minLength: 0)
                if required.count > 1 {
                    Text("\(required.count - open.count)/\(required.count)")
                        .font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .glassEffect(open.isEmpty ? .regular.interactive() : .regular.tint(.orange.opacity(0.25)).interactive(),
                     in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(motion, value: open)
        .accessibilityHint("Shows the question in the chat")
    }
}

/// Claude is waiting for permission: its own choices (allow, always allow, reject), in the
/// strip that says what it wants to do.
struct PermitChips: View {
    let choices: [Choice]
    let permit: (Choice) -> Void
    /// The one tapped, until Claude moves on: it answers at once, the wait shows on it
    @State private var sent: Choice.ID?

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(choices) { c in
                let reject = ["reject", "deny", "no"].contains { c.name.lowercased().contains($0) }
                let mine = sent == c.id
                Button {
                    guard sent == nil else { return }
                    withAnimation(motion) { sent = c.id }
                    permit(c)
                } label: {
                    HStack(spacing: 6) {
                        if mine { ProgressView().controlSize(.mini).tint(reject ? .red : .white) }
                        Text(c.name)
                    }
                    .chip(on: mine ? !reject : !reject && sent == nil, tint: .orange, ink: .red)
                    .opacity(sent == nil || mine ? 1 : 0.35)
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.impact(weight: .light), trigger: sent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: choices) { sent = nil } // asked again, or answered: fresh buttons
        .task(id: sent) { // it never got through: the buttons come back
            guard sent != nil else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { withAnimation(motion) { sent = nil } }
        }
    }
}

/// Lays views out left to right, wrapping to the next line when a row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, point) in zip(subviews, arrange(bounds.width, subviews).points) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                       proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        var points: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width { // wrap
                x = 0
                y += row + spacing
                row = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + row), points)
    }
}

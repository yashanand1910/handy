import SwiftUI

/// Answer without typing: when Claude's last message asks something, each question gets
/// its choices as chips. Pick one per question (several where it says so), then send;
/// anything typed in the reply box goes along with the picks. A question with no choices
/// wants a typed answer, so it shows only what it asks.
struct AnswerCard: View {
    let asks: Asks
    /// Question index -> chosen option indexes
    @Binding var picks: [Int: Set<Int>]
    let dismiss: () -> Void
    @State private var height: CGFloat = 60

    var body: some View {
        // As tall as its questions, up to a cap; past that it scrolls
        ScrollView {
            questions.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(height, 340))
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .sensoryFeedback(.selection, trigger: picks)
    }

    private var questions: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(asks.questions.enumerated()), id: \.offset) { i, q in
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(q.question).font(.caption.weight(.semibold))
                        if q.multi { Text("pick any").font(.caption2).foregroundStyle(.tertiary) }
                        Spacer(minLength: 0)
                        if i == 0 {
                            Button(action: dismiss) {
                                Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                                    .frame(width: 22, height: 22).contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Hide choices")
                        }
                    }
                    .foregroundStyle(.secondary)
                    // No choices: it wants something only you can type (a code, a name)
                    if q.options.isEmpty {
                        Label("Type it below", systemImage: "keyboard")
                            .font(.subheadline).foregroundStyle(.tertiary)
                    } else {
                        FlowLayout(spacing: 6) {
                            ForEach(Array(q.options.enumerated()), id: \.offset) { j, option in
                                let on = picks[i]?.contains(j) == true
                                Button { toggle(i, j, multi: q.multi) } label: {
                                    Text(option)
                                        .font(.subheadline.weight(on ? .semibold : .regular))
                                        .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                                        .multilineTextAlignment(.leading)
                                        .padding(.horizontal, 12).padding(.vertical, 7)
                                        .background(on ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color(.tertiarySystemFill)),
                                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy(duration: 0.18), value: picks)
    }

    private func toggle(_ q: Int, _ option: Int, multi: Bool) {
        var chosen = picks[q] ?? []
        if chosen.contains(option) {
            chosen.remove(option)
        } else if multi {
            chosen.insert(option)
        } else {
            chosen = [option]
        }
        picks[q] = chosen.isEmpty ? nil : chosen
    }
}

extension Asks {
    /// The reply your picks make: the answer alone for one question, a line per question
    /// for several.
    func reply(_ picks: [Int: Set<Int>]) -> String {
        let answered = questions.enumerated().compactMap { i, q -> String? in
            guard let chosen = picks[i], !chosen.isEmpty else { return nil }
            let answer = chosen.sorted().compactMap { q.options.indices.contains($0) ? q.options[$0] : nil }.joined(separator: ", ")
            if questions.count == 1 { return answer }
            return q.question.hasSuffix("?") ? "\(q.question) \(answer)" : "\(q.question): \(answer)"
        }
        return answered.joined(separator: "\n")
    }
}

/// Claude is waiting for permission: its own choices (allow, always allow, reject) as buttons.
struct PermitRow: View {
    let choices: [Choice]
    let permit: (Choice) -> Void

    var body: some View {
        FlowLayout(spacing: gutter) {
            ForEach(choices) { c in
                let reject = ["reject", "deny", "no"].contains { c.name.lowercased().contains($0) }
                Button { permit(c) } label: {
                    Text(c.name).font(.subheadline.weight(.semibold))
                        .foregroundStyle(reject ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                        .padding(.horizontal, 16)
                        .frame(height: MarkdownEditor.lineHeight)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(reject ? Glass.regular.interactive() : Glass.regular.tint(.orange.opacity(0.3)).interactive(), in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

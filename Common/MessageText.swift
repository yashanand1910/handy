import SwiftUI

/// A message's blocks joined into one string, so that one selection can take all of it. Code,
/// quotes and rules are marked with a Card, which the view draws behind them. Tables, images and
/// choices get room as tall as they are, marked too, for RichText to lay them over; a table's
/// room holds its text, unseen, so a selection copies it.
@MainActor final class MessageDocument {
    let parts: [Block]
    /// A code block, table, rule, image or choices span the message's width
    let wide: Bool
    private var composed: [[CGFloat]: NSAttributedString] = [:] // by the embedded views' heights

    init(_ parts: [Block]) {
        self.parts = parts
        wide = parts.contains { switch $0 { case .code, .table, .rule, .image, .ask: true; default: false } }
    }

    func text(heights: [String: CGFloat]) -> NSAttributedString {
        let key = parts.compactMap { $0.embedKey.map { heights[$0] ?? 1 } }
        if let hit = composed[key] { return hit }
        let out = NSMutableAttributedString()

        /// Appends a part as new paragraphs, `gap` below what's there.
        func add(_ s: NSAttributedString, gap: CGFloat = 10, card: Card? = nil) {
            let part = NSMutableAttributedString(attributedString: s)
            if out.length > 0 {
                var keep = out.attributes(at: out.length - 1, effectiveRange: nil)
                keep = keep.filter { [.font, .paragraphStyle, .card].contains($0.key) }
                out.append(NSAttributedString(string: "\n", attributes: keep))
                let first = (part.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
                part.restyle(first) { $0.paragraphSpacingBefore = gap }
            }
            if let card { part.addAttribute(.card, value: card, range: NSRange(location: 0, length: part.length)) }
            out.append(part)
        }

        for part in parts {
            switch part {
            case .prose(let s, _):
                add(s)
            case .quote(let s, _):
                let quote = NSMutableAttributedString(attributedString: s)
                quote.restyle(NSRange(location: 0, length: quote.length)) { $0.firstLineHeadIndent = 13; $0.headIndent = 13 }
                add(quote, card: Card(.quote))
            case .code(let code, let language, let shown):
                let card = Card(.code(code, language: language))
                let lines = NSMutableAttributedString(attributedString: shown)
                lines.restyle(NSRange(location: 0, length: lines.length)) {
                    $0.firstLineHeadIndent = 12; $0.headIndent = 12; $0.tailIndent = -12
                }
                add(Self.space(34), card: card) // the language and Copy
                add(lines, gap: 10, card: card)
                add(Self.space(10), gap: 0, card: card)
            case .table(let id, let header, let rows):
                let key = "table-\(id)"
                add(Self.hidden([header] + rows, height: heights[key] ?? 1), card: Card(.embed(key)))
            case .rule:
                add(Self.space(9), card: Card(.rule))
            case .image, .ask:
                guard let id = part.embedKey else { break }
                add(Self.space(heights[id] ?? 1), card: Card(.embed(id)))
            }
        }
        composed[key] = out
        return out
    }

    /// A table's cells as text nobody sees, a line a row, `height` tall in all.
    private static func hidden(_ rows: [[AttributedString]], height: CGFloat) -> NSAttributedString {
        let text = rows.map { $0.map { String($0.characters) }.joined(separator: "\t") }.joined(separator: "\u{2028}")
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = height / CGFloat(rows.count)
        style.maximumLineHeight = style.minimumLineHeight
        style.lineBreakMode = .byClipping
        return NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 1), .foregroundColor: UIColor.clear,
                                                             .paragraphStyle: style])
    }

    /// An empty line of a set height: room for what a card draws there.
    private static func space(_ height: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        return NSAttributedString(string: " ", attributes: [.font: UIFont.systemFont(ofSize: 1), .paragraphStyle: style, .spacer: true])
    }

    /// What's drawn behind a range of the text
    final class Card: NSObject {
        enum Kind {
            case code(String, language: String?)
            case quote, rule
            /// Room for a view RichText lays over it
            case embed(String)
        }
        let kind: Kind
        init(_ kind: Kind) { self.kind = kind }
    }
}

extension NSAttributedString.Key {
    static let card = NSAttributedString.Key("handy.card")
    static let spacer = NSAttributedString.Key("handy.spacer")
}

private extension NSMutableAttributedString {
    /// Changes the paragraph styles in a range, keeping the rest of each.
    func restyle(_ range: NSRange, _ change: (NSMutableParagraphStyle) -> Void) {
        enumerateAttribute(.paragraphStyle, in: range) { value, r, _ in
            let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            change(style)
            addAttribute(.paragraphStyle, value: style, range: r)
        }
    }
}

/// Text you can select any part of to copy (SwiftUI's Text only copies all of it): a read-only
/// UITextView. Long-pressing its words selects them; anywhere else goes to what's behind it
/// (the message's menu, see messageMenu).
struct MessageText: UIViewRepresentable {
    let document: MessageDocument
    /// Paints the plain text (what's in the label colour) another colour
    var color: UIColor? = nil
    /// How tall each embedded view is; and told where the room for each starts
    let heights: [String: CGFloat]
    let placed: ([String: CGFloat]) -> Void

    func makeUIView(context: Context) -> MessageTextView {
        let view = MessageTextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: MessageTextView, context: Context) {
        view.report = placed
        view.show(document, painted: color, heights: heights)
    }

    /// As wide as its longest line (so bubbles hug it) unless it has cards, as tall as its
    /// wrapped lines.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MessageTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? .greatestFiniteMagnitude
        uiView.show(document, painted: color, heights: heights)
        if let fit = uiView.fit, fit.width == width { return fit.size }
        var w = width
        if !document.wide || !width.isFinite || width == .greatestFiniteMagnitude {
            let used = document.text(heights: heights).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                                options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            w = min(ceil(used.width) + 1, width)
        }
        let size = CGSize(width: w, height: uiView.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height)
        uiView.fit = (width, size)
        return size
    }
}

/// A read-only text view that takes touches only beside its words: a long-press on a line
/// (or between two lines) selects, and one past the end of a short line goes to what's behind.
/// While it has a selection it takes them all, so the handles drag anywhere and a tap beside
/// the words clears it.
final class MessageTextView: UITextView {
    /// What it shows and how big that came out, so a redraw with the same text costs nothing.
    /// Kept on the view, not a coordinator: each view must get its text (the message menu's
    /// lifted copy stayed empty when one that was only measured took it).
    private var document: MessageDocument?
    private var source: NSAttributedString?
    private var paint: UIColor?
    var fit: (width: CGFloat, size: CGSize)?
    /// The cards behind the text, and the width they were placed for (0: to be placed)
    private var cards: [(card: MessageDocument.Card, range: NSRange, views: [UIView])] = []
    private var placed: CGFloat = 0
    private var heights: [String: CGFloat] = [:]
    /// Where the room for each embedded view starts, and who to tell
    var report: (([String: CGFloat]) -> Void)?
    private var tops: [String: CGFloat] = [:]

    /// Shows the document, with its plain parts (what's in the label colour) in another colour
    /// if given.
    func show(_ document: MessageDocument, painted color: UIColor?, heights: [String: CGFloat]) {
        if self.document !== document || paint != color || self.heights != heights { fit = nil }
        self.document = document
        self.heights = heights
        let text = document.text(heights: heights)
        guard source !== text || paint != color else { return }
        // Choices arriving or growing move the text under them: fade, don't jump
        if source != nil && window != nil {
            UIView.transition(with: self, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {}
        }
        let selected = source?.string == text.string ? selectedRange : nil
        source = text
        paint = color
        attributedText = color.map { text.painted($0) } ?? text
        if let selected { selectedRange = selected }

        for view in cards.flatMap(\.views) { view.removeFromSuperview() }
        cards = []
        text.enumerateAttribute(.card, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let card = value as? MessageDocument.Card else { return }
            cards.append((card, range, views(for: card)))
        }
        placed = 0
        setNeedsLayout()
    }

    /// A card's background, and for code its language and Copy button.
    private func views(for card: MessageDocument.Card) -> [UIView] {
        if case .embed = card.kind { return [] }
        let back = CardView(card.kind)
        insertSubview(back, at: 0)
        guard case .code(let code, let language) = card.kind else { return [back] }
        let label = UILabel()
        label.text = language ?? "code"
        label.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
        label.textColor = .secondaryLabel
        addSubview(label)
        let button = UIButton(configuration: Self.copyLabel(copied: false))
        button.accessibilityIdentifier = "copy-code"
        button.addAction(UIAction { [weak button] _ in
            guard let button else { return }
            UIPasteboard.general.string = code
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            button.configuration = Self.copyLabel(copied: true)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                button.configuration = Self.copyLabel(copied: false)
            }
        }, for: .touchUpInside)
        addSubview(button)
        return [back, label, button]
    }

    private static func copyLabel(copied: Bool) -> UIButton.Configuration {
        var c = UIButton.Configuration.plain()
        let font = UIFont.preferredFont(forTextStyle: .caption1)
        c.attributedTitle = AttributedString(copied ? "Copied" : "Copy", attributes: AttributeContainer([.font: font]))
        c.image = UIImage(systemName: copied ? "checkmark" : "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(font: font))
        c.imagePadding = 4
        c.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        return c
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        guard placed != bounds.width, !cards.isEmpty else { return }
        placed = bounds.width
        var found: [String: CGFloat] = [:]
        for (card, range, views) in cards {
            let lines = lines(in: range)
            if case .embed(let id) = card.kind { found[id] = lines.first?.minY }
            guard let first = lines.first, let back = views.first as? CardView else { continue }
            let text = lines.dropFirst().reduce(first) { $0.union($1) }
            let width = bounds.width
            back.frame = CGRect(x: 0, y: text.minY, width: width, height: text.height)
            if views.count == 3 {
                views[1].frame = CGRect(x: 12, y: text.minY, width: width / 2, height: 30)
                let fit = views[2].sizeThatFits(bounds.size).width
                views[2].frame = CGRect(x: width - fit, y: text.minY, width: fit, height: 30)
            }
        }
        if found != tops {
            tops = found
            // Not while SwiftUI is laying out: its state can't change then
            Task { @MainActor [report] in report?(found) }
        }
    }

    /// Where each line of a range is.
    private func lines(in range: NSRange) -> [CGRect] {
        guard let manager = textLayoutManager, let content = manager.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length) else { return [] }
        var out: [CGRect] = []
        manager.ensureLayout(for: manager.documentRange)
        manager.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            guard fragment.rangeInElement.location.compare(end) == .orderedAscending else { return false }
            let origin = fragment.layoutFragmentFrame.origin
            for line in fragment.textLineFragments {
                out.append(line.typographicBounds.offsetBy(dx: origin.x + textContainerInset.left, dy: origin.y + textContainerInset.top))
            }
            return true
        }
        return out
    }

    /// Copies the selection as plain text, without what only lays it out.
    override func copy(_ sender: Any?) {
        guard let text = attributedText, selectedRange.length > 0 else { return }
        let picked = NSMutableAttributedString(attributedString: text.attributedSubstring(from: selectedRange))
        picked.enumerateAttribute(.spacer, in: NSRange(location: 0, length: picked.length), options: .reverse) { value, range, _ in
            if value != nil { picked.replaceCharacters(in: range, with: "") }
        }
        UIPasteboard.general.string = picked.string
            .replacingOccurrences(of: "\u{FFFC}\u{2009}", with: "") // a link's icon
            .replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        if isFirstResponder && selectedRange.length > 0 { return true }
        if cards.contains(where: { $0.views.contains { $0 is UIButton && $0.frame.contains(point) } }) { return true }
        guard let manager = textLayoutManager else { return true }
        let p = CGPoint(x: point.x - textContainerInset.left, y: point.y - textContainerInset.top)
        // The paragraph at that height, then its line nearest to it
        guard let paragraph = manager.textLayoutFragment(for: CGPoint(x: 0, y: p.y)) else { return false }
        let origin = paragraph.layoutFragmentFrame.origin
        let y = p.y - origin.y
        guard let line = paragraph.textLineFragments.min(by: { abs($0.typographicBounds.midY - y) < abs($1.typographicBounds.midY - y) }) else { return false }
        let x = p.x - origin.x
        return x >= line.typographicBounds.minX - 6 && x <= line.typographicBounds.maxX + 6
    }
}

/// A card's background: a code block's box, a quote's bar, a rule's line. It is
/// given the frame of its text.
private final class CardView: UIView {
    private let kind: MessageDocument.Card.Kind
    private let mark = UIView() // the quote's bar, the rule, the line under a code block's header

    init(_ kind: MessageDocument.Card.Kind) {
        self.kind = kind
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerCurve = .continuous
        addSubview(mark)
        switch kind {
        case .code:
            backgroundColor = .secondarySystemBackground
            layer.cornerRadius = 14
            mark.backgroundColor = UIColor.separator.withAlphaComponent(0.3)
        case .quote:
            mark.layer.cornerRadius = 1.5
        case .rule:
            mark.backgroundColor = .separator
        case .embed:
            break // has no card view
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: CardView, _: UITraitCollection) in view.outline() }
        outline()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func outline() {
        switch kind {
        case .code:
            layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
            layer.borderColor = UIColor.separator.withAlphaComponent(0.5).resolvedColor(with: traitCollection).cgColor
        case .quote, .rule, .embed:
            break
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        switch kind {
        case .code: mark.frame = CGRect(x: 0, y: 30, width: bounds.width, height: 1)
        case .quote:
            mark.backgroundColor = tintColor.withAlphaComponent(0.6)
            mark.frame = CGRect(x: 0, y: 0, width: 3, height: bounds.height)
        case .rule: mark.frame = CGRect(x: 0, y: bounds.midY, width: bounds.width, height: 1 / max(traitCollection.displayScale, 1))
        case .embed: mark.frame = .zero
        }
    }
}

private extension NSAttributedString {
    /// With its plain text (what's in the label colour) in another colour.
    func painted(_ color: UIColor) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: self)
        enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: length)) { value, range, _ in
            if (value as? UIColor) == UIColor.label { out.addAttribute(.foregroundColor, value: color, range: range) }
        }
        return out
    }
}

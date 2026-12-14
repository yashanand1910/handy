import SwiftUI

/// Claude's replies, rendered natively: Foundation parses the Markdown, and each block
/// (heading, paragraph, list item, quote, table, code, image) is plain SwiftUI. Inline bold,
/// italic, strikethrough, code and links come from the parsed attributes.
struct RichText: View {
    let text: String
    var links = true
    /// Paints the plain text another colour (white on a failed bubble)
    var color: UIColor? = nil
    /// What the message asks you, and the view for one question's choices: drawn right under
    /// the paragraph that asks it. `labelled`: the text above doesn't say which question the
    /// choices answer (two asked in one paragraph, or no line known), so they need its name.
    var asks: Asks? = nil
    var ask: ((_ question: Int, _ labelled: Bool) -> AnyView)? = nil
    @Environment(\.lifted) private var lifted

    var body: some View {
        let blocks = MarkdownBlocks.parse(asks?.marked(text) ?? text)
        let placed: [Int?] = blocks.map { if case .ask(let i) = $0 { return i }; return nil }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { n, block in
                if case .ask(let i) = block {
                    if let ask, !lifted {
                        ask(i, (n > 0 && placed[n - 1] != nil) || (n + 1 < placed.count && placed[n + 1] != nil))
                    }
                } else {
                    BlockView(block: block, color: color)
                }
            }
            // Questions with no line to go under: after the message
            if let asks, let ask, !lifted {
                ForEach(asks.questions.indices.filter { !placed.contains($0) }, id: \.self) { ask($0, true) }
            }
            if links {
                ForEach(Self.links(in: text), id: \.self) { LinkCard(url: $0) }
            }
        }
        .textSelection(.enabled) // table cells; the rest is SelectableText
    }

    @MainActor private static var linkCache: [String: [URL]] = [:]

    /// Up to three distinct web links, for cards. Found once per text: the chat redraws often.
    @MainActor static func links(in text: String) -> [URL] {
        if let hit = linkCache[text] { return hit }
        let found = findLinks(in: text)
        if linkCache.count > 500 { linkCache.removeAll() }
        linkCache[text] = found
        return found
    }

    private static func findLinks(in text: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var out: [URL] = []
        for m in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = m.url, ["http", "https"].contains(url.scheme), !out.contains(url) else { continue }
            out.append(url)
            if out.count == 3 { break }
        }
        return out
    }
}

enum Block {
    /// Paragraphs, headings and list items in a row, as one text: a selection runs across them.
    /// And each on its own, for where a text view draws nothing (see Paragraph)
    case prose(NSAttributedString, [Paragraph])
    case quote(NSAttributedString, AttributedString)
    case code(String, language: String?, shown: NSAttributedString)
    case table(header: [AttributedString], rows: [[AttributedString]])
    case image(URL)
    case rule
    /// The choices for question i of what the message asks, after the paragraph that asks it
    case ask(Int)
}

/// One paragraph of a prose run as plain SwiftUI draws it, for the message menu's lifted copy
/// of a message: a UITextView (SelectableText) comes out empty in a context menu's preview.
struct Paragraph {
    let text: AttributedString
    var heading = 0 // its level; 0: not a heading
    var marker: String? = nil // a list item's, on its first paragraph
    var depth = 0 // a list item's nesting; 0: not a list item
}

extension EnvironmentValues {
    /// Drawn as the message menu's lifted copy: text as plain SwiftUI, not text views
    @Entry var lifted = false
}

enum MarkdownBlocks {
    @MainActor private static var cache: [String: [Block]] = [:]
    @MainActor private static var cachedSize = UIContentSizeCategory.unspecified

    /// Parsed and styled once per text: the chat redraws often, and the fonts are built in.
    @MainActor static func parse(_ text: String) -> [Block] {
        let size = UITraitCollection.current.preferredContentSizeCategory
        if size != cachedSize || cache.count > 400 { cache.removeAll() } // the text size changed
        cachedSize = size
        if let hit = cache[text] { return hit }
        let blocks = build(text)
        cache[text] = blocks
        return blocks
    }

    private static func build(_ text: String) -> [Block] {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let doc = try? AttributedString(markdown: text, options: options) else {
            var plain = String.UnicodeScalarView()
            plain.append(contentsOf: text.unicodeScalars.filter { Asks.index(of: $0) == nil })
            let text = String(plain)
            return [.prose(paragraph(AttributedString(text), above: 0), [Paragraph(text: AttributedString(text))])]
        }
        var blocks: [Block] = []
        var prose: NSMutableAttributedString? // the run of paragraphs, headings and list items so far
        var plain: [Paragraph] = [] // the same run, one by one
        var bulleted = Set<Int>() // list items that already got their marker
        var table: (id: Int, header: [AttributedString], rows: [Int: [AttributedString]])?

        /// Ends the run of text and the table, before a block of another kind.
        func flush() {
            if let p = prose, p.length > 0 { blocks.append(.prose(p, plain)) }
            prose = nil
            plain = []
            guard let t = table else { return }
            blocks.append(.table(header: t.header, rows: t.rows.keys.sorted().map { t.rows[$0]! }))
            table = nil
        }

        /// Adds a paragraph to the run: `make` gets the space above it (none when it starts the run).
        func add(_ one: Paragraph, _ make: (CGFloat) -> NSAttributedString) {
            plain.append(one)
            guard let p = prose, p.length > 0 else {
                prose = NSMutableAttributedString(attributedString: make(0))
                return
            }
            p.append(NSAttributedString(string: "\n", attributes: p.attributes(at: p.length - 1, effectiveRange: nil)))
            p.append(make(10))
        }

        for (intent, range) in doc.runs[\.presentationIntent] {
            var content = styleInline(AttributedString(doc[range]))
            let comps = intent?.components ?? []
            let kind = comps.first?.kind

            // A question asked here (see Asks.mark): its choices come right after this block.
            // (Not inside a table, which would end there: those go after the message.)
            var asked: [Int] = []
            while let at = content.unicodeScalars.firstIndex(where: { Asks.index(of: $0) != nil }) {
                if let i = Asks.index(of: content.unicodeScalars[at]) { asked.append(i) }
                content.removeSubrange(at..<content.unicodeScalars.index(after: at))
            }
            defer {
                if !asked.isEmpty && table == nil {
                    flush()
                    blocks += asked.map { .ask($0) }
                }
            }

            if case .tableCell = kind {
                guard let tableID = comps.first(where: { if case .table = $0.kind { return true }; return false })?.identity else { continue }
                if table?.id != tableID {
                    flush()
                    table = (tableID, [], [:])
                }
                if comps.contains(where: { $0.kind == .tableHeaderRow }) {
                    table?.header.append(content)
                } else if let row = comps.compactMap({ c -> Int? in if case .tableRow(let i) = c.kind { return i }; return nil }).first {
                    table?.rows[row, default: []].append(content)
                }
                continue
            }
            if table != nil { flush() }

            // Images become their own blocks; the rest of the paragraph stays text.
            var images: [URL] = []
            for run in content.runs where run.imageURL != nil {
                images.append(run.imageURL!)
            }
            if !images.isEmpty {
                for run in content.runs.reversed() where run.imageURL != nil { content.removeSubrange(run.range) }
            }
            defer {
                if !images.isEmpty {
                    flush()
                    blocks += images.map { .image($0) }
                }
            }
            if images.count > 0 && content.characters.allSatisfy(\.isWhitespace) { continue }

            switch kind {
            case .codeBlock(let lang):
                var code = String(content.characters)
                while code.hasSuffix("\n") { code.removeLast() }
                flush()
                blocks.append(.code(code, language: lang?.isEmpty == false ? lang : nil, shown: Highlighter.highlight(code)))
            case .thematicBreak:
                flush()
                blocks.append(.rule)
            case .header(let level):
                let style: UIFont.TextStyle = level == 1 ? .title2 : level == 2 ? .title3 : level == 3 ? .headline : .subheadline
                add(Paragraph(text: content, heading: level)) { paragraph(content, style: style, bold: level != 3, above: $0 == 0 ? 0 : $0 + (level <= 2 ? 6 : 2)) }
            default:
                let items = comps.filter { if case .listItem = $0.kind { return true }; return false }
                if let item = items.first {
                    var marker: String?
                    if !bulleted.contains(item.identity) {
                        bulleted.insert(item.identity)
                        let ordered = comps.first { $0.kind == .orderedList || $0.kind == .unorderedList }?.kind == .orderedList
                        if case .listItem(let n) = item.kind, ordered {
                            marker = "\(n)."
                        } else {
                            marker = ["•", "◦", "▪︎"][min(items.count - 1, 2)]
                        }
                    }
                    add(Paragraph(text: content, marker: marker, depth: items.count)) { paragraph(content, above: $0, item: (marker, items.count)) }
                } else if comps.contains(where: { $0.kind == .blockQuote }) {
                    flush()
                    blocks.append(.quote(paragraph(content, color: .secondaryLabel, above: 0), content))
                } else {
                    add(Paragraph(text: content)) { paragraph(content, above: $0) }
                }
            }
        }
        flush()
        return blocks
    }

    /// Inline code gets a tinted chip; everything else SwiftUI already styles (table cells).
    private static func styleInline(_ s: AttributedString) -> AttributedString {
        var s = s
        for run in s.runs where run.inlinePresentationIntent?.contains(.code) == true {
            s[run.range].font = .system(.body, design: .monospaced).weight(.medium)
            s[run.range].foregroundColor = Color(.systemPink)
            s[run.range].backgroundColor = Color(.tertiarySystemFill)
        }
        return s
    }

    /// One paragraph in UIKit terms: the parsed Markdown's inline styles (bold, italic,
    /// strikethrough, code, links), the space above it, and for a list item its marker (right
    /// aligned in its column, as wide as "10." needs) and its indent.
    private static func paragraph(_ s: AttributedString, style: UIFont.TextStyle = .body, bold: Bool = false, color: UIColor = .label,
                                  above: CGFloat, item: (marker: String?, depth: Int)? = nil) -> NSAttributedString {
        var base = UIFont.preferredFont(forTextStyle: style)
        if bold, let d = base.fontDescriptor.withSymbolicTraits(.traitBold) { base = UIFont(descriptor: d, size: 0) }
        let place = NSMutableParagraphStyle()
        place.paragraphSpacingBefore = above
        let out = NSMutableAttributedString()
        if let item {
            let font = UIFont.monospacedDigitSystemFont(ofSize: base.pointSize, weight: .regular)
            let marker = item.marker ?? ""
            let column = max(14, ceil((marker as NSString).size(withAttributes: [.font: font]).width))
            let indent = CGFloat(item.depth - 1) * 20
            place.tabStops = [NSTextTab(textAlignment: .right, location: indent + column), NSTextTab(textAlignment: .left, location: indent + column + 8)]
            place.firstLineHeadIndent = indent
            place.headIndent = indent + column + 8
            out.append(NSAttributedString(string: "\t\(marker)\t", attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel]))
        }
        var lastLink: URL?
        for run in s.runs {
            defer { lastLink = run.link }
            var font = base
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            if let i = run.inlinePresentationIntent {
                var traits = base.fontDescriptor.symbolicTraits
                if i.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if i.contains(.emphasized) { traits.insert(.traitItalic) }
                if let d = base.fontDescriptor.withSymbolicTraits(traits) { font = UIFont(descriptor: d, size: 0) }
                if i.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if i.contains(.code) {
                    font = .monospacedSystemFont(ofSize: base.pointSize, weight: .medium)
                    attrs[.foregroundColor] = UIColor.systemPink
                    attrs[.backgroundColor] = UIColor.tertiarySystemFill
                }
            }
            if let url = run.link { attrs[.link] = url }
            attrs[.font] = font
            // A web link starts with its site's icon (once, though bold or code split it in runs)
            if let url = run.link, url != lastLink, ["http", "https"].contains(url.scheme), let host = url.host() {
                out.append(FaviconAttachment.string(host: host, url: url, font: font))
            }
            // A line break inside the paragraph stays inside it (a new line would be a new paragraph)
            out.append(NSAttributedString(string: String(s[run.range].characters).replacingOccurrences(of: "\n", with: "\u{2028}"), attributes: attrs))
        }
        out.addAttribute(.paragraphStyle, value: place, range: NSRange(location: 0, length: out.length))
        return out
    }
}

struct BlockView: View {
    let block: Block
    var color: UIColor? = nil
    @Environment(\.lifted) private var lifted

    var body: some View {
        switch block {
        case .prose(let s, let paragraphs):
            if lifted {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, p in plain(p) }
                }
                .foregroundStyle(Color(color ?? .label))
            } else {
                SelectableText(text: s, color: color)
            }
        case .quote(let s, let text):
            HStack(spacing: 10) {
                Capsule().fill(.tint.opacity(0.6)).frame(width: 3)
                if lifted { Text(text).foregroundStyle(.secondary) } else { SelectableText(text: s) }
            }
        case .code(let code, let lang, let shown):
            CodeCard(code: code, language: lang, shown: shown)
        case .table(let header, let rows):
            TableCard(header: header, rows: rows)
        case .image(let url):
            RemoteImage(url: url)
        case .rule:
            Divider().padding(.vertical, 4)
        case .ask:
            EmptyView() // RichText draws it: it knows what the message asks
        }
    }
}

extension BlockView {
    /// A paragraph, heading or list item as plain SwiftUI, laid out like the text view's.
    @ViewBuilder fileprivate func plain(_ p: Paragraph) -> some View {
        if p.heading > 0 {
            Text(p.text)
                .font(p.heading == 1 ? .title2 : p.heading == 2 ? .title3 : p.heading == 3 ? .headline : .subheadline)
                .fontWeight(p.heading == 3 ? nil : .bold)
                .padding(.top, p.heading <= 2 ? 6 : 2)
        } else if p.depth > 0 {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(p.marker ?? " ").foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 14, alignment: .trailing)
                Text(p.text)
            }
            .padding(.leading, CGFloat(p.depth - 1) * 20)
        } else {
            Text(p.text)
        }
    }
}

/// Text you can select any part of to copy (SwiftUI's Text only copies all of it): a read-only
/// UITextView. Long-pressing its words selects them; anywhere else goes to what's behind it
/// (the message's menu, see messageMenu).
struct SelectableText: UIViewRepresentable {
    let text: NSAttributedString
    /// Paints the plain text (what's in the label colour) another colour
    var color: UIColor? = nil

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

    func updateUIView(_ view: MessageTextView, context: Context) { view.show(text, painted: color) }

    /// As wide as its longest line (so bubbles hug it), as tall as its wrapped lines.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MessageTextView, context: Context) -> CGSize? {
        uiView.show(text, painted: color)
        let width = proposal.width ?? .greatestFiniteMagnitude
        if let fit = uiView.fit, fit.width == width { return fit.size }
        let used = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let w = min(ceil(used.width) + 1, width)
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
    private var source: NSAttributedString?
    private var paint: UIColor?
    var fit: (width: CGFloat, size: CGSize)?

    /// Shows the text, with its plain parts (what's in the label colour) in another colour if given.
    func show(_ text: NSAttributedString, painted color: UIColor?) {
        guard source !== text || paint != color else { return }
        source = text
        paint = color
        fit = nil
        attributedText = color.map { text.painted($0) } ?? text
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        if isFirstResponder && selectedRange.length > 0 { return true }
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

/// A code block: language and copy on top, highlighted code scrolling sideways below.
struct CodeCard: View {
    let code: String
    let language: String?
    let shown: NSAttributedString // highlighted
    @Environment(\.lifted) private var lifted

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "code").font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                CopyButton { UIPasteboard.general.string = code }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider().opacity(0.5)
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if lifted {
                        Text(code).font(.system(.callout, design: .monospaced)).lineSpacing(3)
                    } else {
                        SelectableText(text: shown)
                    }
                }
                    .padding(12)
                    .fixedSize()
            }
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(.separator).opacity(0.4)))
    }
}

struct TableCard: View {
    let header: [AttributedString]
    let rows: [[AttributedString]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, h in
                        Text(h).font(.subheadline.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .background(Color(.tertiarySystemFill))
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell).font(.subheadline).padding(.horizontal, 12).padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .background(i.isMultiple(of: 2) ? Color.clear : Color(.quaternarySystemFill))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(.separator).opacity(0.5)))
        }
    }
}

/// A small, language-agnostic highlighter: comments, strings, numbers, keywords and types.
enum Highlighter {
    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.anchorsMatchLines]) }
    private static let keywords = rx(#"\b(func|let|var|if|else|for|while|return|import|package|struct|class|enum|case|switch|default|guard|in|go|defer|type|interface|const|def|from|as|async|await|try|catch|throw|throws|new|public|private|static|final|self|nil|null|true|false|None|True|False|fn|pub|mut|impl|use|match|export|function|do|done|then|fi|esac|echo|local|sudo|with|not|and|or|is|where|extension|protocol|some|any)\b"#)
    private static let types = rx(#"\b[A-Z][A-Za-z0-9_]+\b"#)
    private static let numbers = rx(#"\b\d+(\.\d+)?\b"#)
    private static let strings = rx(#""(\\.|[^"\\\n])*"|'(\\.|[^'\\\n])*'|`[^`\n]*`"#)
    private static let comments = rx(#"//.*$|(?<![\w$])#(?![!{]).*$|/\*[\s\S]*?\*/|--\s.*$"#)

    /// The code in the callout monospaced font, coloured. Done once per block (MarkdownBlocks' cache).
    static func highlight(_ code: String) -> NSAttributedString {
        let lines = NSMutableParagraphStyle()
        lines.lineSpacing = 3
        let font = UIFont.monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
        let s = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: lines])
        func paint(_ r: NSRegularExpression, _ color: UIColor) {
            for m in r.matches(in: code, range: NSRange(location: 0, length: s.length)) {
                s.addAttribute(.foregroundColor, value: color, range: m.range)
            }
        }
        // Later paints win: comments and strings override keywords inside them.
        paint(types, .systemTeal)
        paint(numbers, .systemBlue)
        paint(keywords, .systemPink)
        paint(strings, .systemRed)
        paint(comments, .secondaryLabel)
        return s
    }
}

struct CopyButton: View {
    let copy: () -> Void
    @State private var copied = false

    var body: some View {
        Button {
            copy()
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.caption)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
        .animation(.snappy, value: copied)
    }
}

/// An image in Claude's reply: loaded only when you tap it (see LinkCard for why).
struct RemoteImage: View {
    let url: URL
    @State private var load = false

    var body: some View {
        if load {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                RoundedRectangle(cornerRadius: 12).fill(.quaternary).frame(height: 160).overlay { ProgressView() }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            Button { load = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "photo").foregroundStyle(.secondary).frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Image").font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                        Text("Tap to load from \(url.host() ?? "the web")").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(height: 56)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}

/// Inline-only Markdown, for short text like your own messages.
func inlineMarkdown(_ s: String) -> AttributedString {
    (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
}

/// Your messages as Markdown, with each line you typed kept a line (Markdown would join
/// them), except inside code blocks.
func keepingLineBreaks(_ text: String) -> String {
    var fenced = false
    return text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
        if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { fenced.toggle(); return String(line) }
        return fenced || line.isEmpty ? String(line) : line + "  "
    }.joined(separator: "\n")
}

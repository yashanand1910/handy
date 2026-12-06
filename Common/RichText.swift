import SwiftUI

/// Claude's replies, rendered natively: Foundation parses the Markdown, and each block
/// (heading, paragraph, list item, quote, table, code, image) is plain SwiftUI. Inline bold,
/// italic, strikethrough, code and links come from the parsed attributes.
struct RichText: View {
    let text: String
    var links = true
    var color: UIColor = .label

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(MarkdownBlocks.parse(text).enumerated()), id: \.offset) { _, block in
                BlockView(block: block, color: color)
            }
            if links {
                ForEach(Self.links(in: text), id: \.self) { LinkCard(url: $0) }
            }
        }
        .textSelection(.enabled)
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
    case text(AttributedString, Style)
    case item(AttributedString, marker: String?, depth: Int)
    case quote(AttributedString)
    case code(String, language: String?)
    case table(header: [AttributedString], rows: [[AttributedString]])
    case image(URL)
    case rule

    enum Style { case paragraph, heading(Int) }
}

enum MarkdownBlocks {
    @MainActor private static var cache: [String: [Block]] = [:]

    @MainActor static func parse(_ text: String) -> [Block] {
        if let hit = cache[text] { return hit }
        let blocks = build(text)
        if cache.count > 400 { cache.removeAll() }
        cache[text] = blocks
        return blocks
    }

    private static func build(_ text: String) -> [Block] {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let doc = try? AttributedString(markdown: text, options: options) else {
            return [.text(AttributedString(text), .paragraph)]
        }
        var blocks: [Block] = []
        var bulleted = Set<Int>() // list items that already got their marker
        var table: (id: Int, header: [AttributedString], rows: [Int: [AttributedString]])?

        func flushTable() {
            guard let t = table else { return }
            blocks.append(.table(header: t.header, rows: t.rows.keys.sorted().map { t.rows[$0]! }))
            table = nil
        }

        for (intent, range) in doc.runs[\.presentationIntent] {
            var content = styleInline(AttributedString(doc[range]))
            let comps = intent?.components ?? []
            let kind = comps.first?.kind

            if case .tableCell = kind {
                guard let tableID = comps.first(where: { if case .table = $0.kind { return true }; return false })?.identity else { continue }
                if table?.id != tableID {
                    flushTable()
                    table = (tableID, [], [:])
                }
                if comps.contains(where: { $0.kind == .tableHeaderRow }) {
                    table?.header.append(content)
                } else if let row = comps.compactMap({ c -> Int? in if case .tableRow(let i) = c.kind { return i }; return nil }).first {
                    table?.rows[row, default: []].append(content)
                }
                continue
            }
            flushTable()

            // Images become their own blocks; the rest of the paragraph stays text.
            var images: [URL] = []
            for run in content.runs where run.imageURL != nil {
                images.append(run.imageURL!)
            }
            if !images.isEmpty {
                for run in content.runs.reversed() where run.imageURL != nil { content.removeSubrange(run.range) }
            }
            defer { blocks += images.map { .image($0) } }
            if images.count > 0 && content.characters.allSatisfy(\.isWhitespace) { continue }

            switch kind {
            case .codeBlock(let lang):
                var code = String(content.characters)
                while code.hasSuffix("\n") { code.removeLast() }
                blocks.append(.code(code, language: lang?.isEmpty == false ? lang : nil))
            case .thematicBreak:
                blocks.append(.rule)
            case .header(let level):
                blocks.append(.text(content, .heading(level)))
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
                    blocks.append(.item(content, marker: marker, depth: items.count))
                } else if comps.contains(where: { $0.kind == .blockQuote }) {
                    blocks.append(.quote(content))
                } else {
                    blocks.append(.text(content, .paragraph))
                }
            }
        }
        flushTable()
        return blocks
    }

    /// Inline code gets a tinted chip; everything else SwiftUI already styles.
    private static func styleInline(_ s: AttributedString) -> AttributedString {
        var s = s
        for run in s.runs where run.inlinePresentationIntent?.contains(.code) == true {
            s[run.range].font = .system(.body, design: .monospaced).weight(.medium)
            s[run.range].foregroundColor = Color(.systemPink)
            s[run.range].backgroundColor = Color(.tertiarySystemFill)
        }
        return s
    }
}

struct BlockView: View {
    let block: Block
    var color: UIColor = .label

    var body: some View {
        switch block {
        case .text(let s, .paragraph):
            SelectableText(text: s, color: color)
        case .text(let s, .heading(let level)):
            SelectableText(text: s, style: level == 1 ? .title2 : level == 2 ? .title3 : level == 3 ? .headline : .subheadline,
                           bold: level != 3, color: color)
                .padding(.top, level <= 2 ? 6 : 2)
        case .item(let s, let marker, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker ?? " ")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 14, alignment: .trailing)
                SelectableText(text: s, color: color)
            }
            .padding(.leading, CGFloat(depth - 1) * 20)
        case .quote(let s):
            HStack(spacing: 10) {
                Capsule().fill(.tint.opacity(0.6)).frame(width: 3)
                SelectableText(text: s, color: .secondaryLabel)
            }
        case .code(let code, let lang):
            CodeCard(code: code, language: lang)
        case .table(let header, let rows):
            TableCard(header: header, rows: rows)
        case .image(let url):
            RemoteImage(url: url)
        case .rule:
            Divider().padding(.vertical, 4)
        }
    }
}

/// Text you can select part of to copy (SwiftUI's Text only copies all of it): a read-only
/// UITextView. Long-pressing it selects; around it, the message's menu (messageMenu).
struct SelectableText: UIViewRepresentable {
    let text: AttributedString
    var style: UIFont.TextStyle = .body
    var bold = false
    var color: UIColor = .label
    @Environment(\.lineLimit) private var lineLimit

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.lineBreakMode = .byTruncatingTail
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        view.textContainer.maximumNumberOfLines = lineLimit ?? 0
        let s = attributed
        if view.attributedText != s { view.attributedText = s }
    }

    /// As wide as its longest line (so bubbles hug it), as tall as its wrapped lines (up to
    /// the line limit).
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? .greatestFiniteMagnitude
        let used = attributed.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let w = min(ceil(used.width), width)
        uiView.textContainer.maximumNumberOfLines = lineLimit ?? 0
        return CGSize(width: w, height: uiView.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height)
    }

    /// The parsed Markdown's inline styles (bold, italic, strikethrough, code, links) in UIKit terms.
    private var attributed: NSAttributedString {
        var base = UIFont.preferredFont(forTextStyle: style)
        if bold, let d = base.fontDescriptor.withSymbolicTraits(.traitBold) { base = UIFont(descriptor: d, size: 0) }
        let out = NSMutableAttributedString()
        for run in text.runs {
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
            out.append(NSAttributedString(string: String(text[run.range].characters), attributes: attrs))
        }
        return out
    }
}

/// A code block: language and copy on top, highlighted code scrolling sideways below.
struct CodeCard: View {
    let code: String
    let language: String?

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
                Text(Highlighter.highlight(code, language: language))
                    .font(.system(.callout, design: .monospaced))
                    .lineSpacing(3)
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

    static func highlight(_ code: String, language: String?) -> AttributedString {
        var s = AttributedString(code)
        func paint(_ r: NSRegularExpression, _ color: Color) {
            for m in r.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                if let range = Range(m.range, in: s) { s[range].foregroundColor = color }
            }
        }
        // Later paints win: comments and strings override keywords inside them.
        paint(types, Color(.systemTeal))
        paint(numbers, Color(.systemBlue))
        paint(keywords, Color(.systemPink))
        paint(strings, Color(.systemRed))
        paint(comments, Color(.secondaryLabel))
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

/// A link from Claude's reply: where it goes, to open in the browser. Nothing is fetched
/// for it. Text Claude writes can come from a web page or file it read, so loading a URL
/// just because it appeared would let that text send data out (or track you) unasked.
struct LinkCard: View {
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 10) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.host() ?? url.absoluteString)
                        .font(.subheadline.weight(.medium)).lineLimit(1)
                        .foregroundStyle(.primary)
                    Text(url.path().isEmpty || url.path() == "/" ? url.absoluteString : url.path())
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(10)
            .frame(height: 56)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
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

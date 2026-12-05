import SwiftUI
import UIKit

/// The reply box: a text view that styles Markdown as you type (headings, bold, italic, code,
/// lists, quotes, links) and grows up to a few lines, then scrolls inside. Select text for a
/// Format menu (or ⌘B, ⌘I, ⌘E, ⌘K); lists continue on Return and end on an empty item.
struct MarkdownEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var maxLines: CGFloat = 6
    /// Takes images pasted into the box; nil pastes text only
    var pasteImages: (([UIImage]) -> Void)? = nil

    /// One line's height: the input's button matches it.
    static var lineHeight: CGFloat { ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight + 16) }

    func makeUIView(context: Context) -> UITextView {
        let v = MarkdownTextView()
        v.format = { [weak coordinator = context.coordinator, weak v] f in
            if let coordinator, let v { coordinator.apply(f, in: v) }
        }
        v.font = .preferredFont(forTextStyle: .body)
        v.adjustsFontForContentSizeCategory = true
        v.backgroundColor = .clear
        // Always scrollable: the height cap does the rest, so the caret's line is never hidden
        v.isScrollEnabled = true
        v.showsVerticalScrollIndicator = true
        v.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        v.textContainer.lineFragmentPadding = 0
        v.delegate = context.coordinator
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.text = text
        MarkdownHighlighter.apply(to: v)
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        context.coordinator.parent = self
        (v as? MarkdownTextView)?.pasteImages = pasteImages
        if v.text != text {
            v.text = text
            MarkdownHighlighter.apply(to: v)
        }
        // Now, in the change's own transaction, so the keyboard and the box above it move as one
        // (a turn later they jumped). Not in a window yet: on the next turn.
        if focused != v.isFirstResponder, !(focused ? v.becomeFirstResponder() : v.resignFirstResponder()) {
            DispatchQueue.main.async { _ = focused ? v.becomeFirstResponder() : v.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 300
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let cap = (uiView.font?.lineHeight ?? 20) * maxLines + 16
        return CGSize(width: width, height: max(Self.lineHeight, min(fit.height, cap)))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MarkdownEditor
        init(_ parent: MarkdownEditor) { self.parent = parent }

        func textViewDidChange(_ v: UITextView) {
            MarkdownHighlighter.apply(to: v)
            parent.text = v.text
            // The box may have just grown or hit its cap: keep the caret's line in view
            DispatchQueue.main.async { v.scrollRangeToVisible(v.selectedRange) }
        }

        func textViewDidBeginEditing(_ v: UITextView) { if !parent.focused { parent.focused = true } }
        func textViewDidEndEditing(_ v: UITextView) { if parent.focused { parent.focused = false } }

        // MARK: Formatting

        func textView(_ v: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0 else { return UIMenu(children: suggestedActions) }
            let actions = MarkdownFormat.allCases.map { f in
                UIAction(title: f.title, image: UIImage(systemName: f.symbol)) { [weak self, weak v] _ in
                    if let self, let v { self.apply(f, in: v) }
                }
            }
            let menu = UIMenu(title: "Format", image: UIImage(systemName: "textformat"), children: actions)
            return UIMenu(children: [menu] + suggestedActions)
        }

        /// Wraps the selection in the format's markers, or unwraps it if it's already wrapped.
        /// Line formats (quote, heading) prefix each selected line instead.
        func apply(_ f: MarkdownFormat, in v: UITextView) {
            let ns = v.text as NSString
            let sel = v.selectedRange
            if let prefix = f.linePrefix {
                let lines = ns.lineRange(for: sel)
                let block = ns.substring(with: lines)
                var parts = block.components(separatedBy: "\n")
                let trailing = parts.last == "" ? parts.removeLast() : nil
                let on = parts.allSatisfy { $0.isEmpty || $0.hasPrefix(prefix) }
                parts = parts.map { $0.isEmpty ? $0 : on ? String($0.dropFirst(prefix.count)) : prefix + $0 }
                let new = parts.joined(separator: "\n") + (trailing != nil ? "\n" : "")
                replace(v, lines, new)
                v.selectedRange = NSRange(location: lines.location, length: (new as NSString).length - (trailing != nil ? 1 : 0))
                return
            }
            let (open, close) = f.markers
            let o = (open as NSString).length, c = (close as NSString).length
            // Already wrapped (markers just outside the selection): take them off
            if sel.location >= o, sel.location + sel.length + c <= ns.length,
               ns.substring(with: NSRange(location: sel.location - o, length: o)) == open,
               ns.substring(with: NSRange(location: sel.location + sel.length, length: c)) == close {
                replace(v, NSRange(location: sel.location - o, length: sel.length + o + c), ns.substring(with: sel))
                v.selectedRange = NSRange(location: sel.location - o, length: sel.length)
                return
            }
            let inner = ns.substring(with: sel)
            replace(v, sel, open + inner + close)
            if f == .link {
                // Select "url", ready to paste over
                v.selectedRange = NSRange(location: sel.location + o + sel.length + 2, length: 3)
            } else {
                v.selectedRange = NSRange(location: sel.location + o, length: sel.length)
            }
        }

        /// An edit through UITextInput, so undo and textViewDidChange see it.
        private func replace(_ v: UITextView, _ r: NSRange, _ s: String) {
            guard let start = v.position(from: v.beginningOfDocument, offset: r.location),
                  let end = v.position(from: start, offset: r.length),
                  let range = v.textRange(from: start, to: end) else { return }
            v.replace(range, withText: s)
        }

        // MARK: Lists

        private static let item = try! NSRegularExpression(pattern: #"^(\s*)([-*+]|(\d+)([.)]))( \[[ xX]\])? "#)

        /// Return continues a list (next number, a fresh checkbox) and ends it on an empty item;
        /// Backspace right after a marker removes the whole marker.
        func textView(_ v: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            let ns = v.text as NSString
            let lineStart = ns.lineRange(for: NSRange(location: range.location, length: 0)).location
            let before = ns.substring(with: NSRange(location: lineStart, length: range.location - lineStart))
            guard let m = Self.item.firstMatch(in: before, range: NSRange(location: 0, length: (before as NSString).length)) else {
                return true
            }
            let marker = (before as NSString).substring(with: m.range)
            let rest = (before as NSString).substring(from: m.range.length)
            if text == "\n" && range.length == 0 {
                let lineEnd = NSMaxRange(ns.lineRange(for: NSRange(location: range.location, length: 0)))
                let after = ns.substring(with: NSRange(location: range.location, length: lineEnd - range.location))
                if rest.trimmingCharacters(in: .whitespaces).isEmpty && after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // An empty item: end the list
                    replace(v, NSRange(location: lineStart, length: range.location - lineStart), "")
                    return false
                }
                let g = { (i: Int) in m.range(at: i).location == NSNotFound ? "" : (before as NSString).substring(with: m.range(at: i)) }
                var next = g(2)
                if let n = Int(g(3)) { next = "\(n + 1)" + g(4) }
                let box = g(5).isEmpty ? "" : " [ ]"
                replace(v, range, "\n" + g(1) + next + box + " ")
                return false
            }
            if text.isEmpty && range.length == 1 && rest.isEmpty && NSMaxRange(range) == lineStart + (marker as NSString).length {
                // Backspace right after the marker: the marker goes, not just its space
                replace(v, NSRange(location: lineStart, length: (marker as NSString).length), "")
                return false
            }
            return true
        }
    }
}

/// What the Format menu (and ⌘ shortcuts) can do to a selection.
enum MarkdownFormat: CaseIterable {
    case bold, italic, strike, code, link, quote, heading

    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .strike: "Strikethrough"
        case .code: "Code"
        case .link: "Link"
        case .quote: "Quote"
        case .heading: "Heading"
        }
    }

    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .strike: "strikethrough"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        case .quote: "text.quote"
        case .heading: "textformat.size"
        }
    }

    var markers: (String, String) {
        switch self {
        case .bold: ("**", "**")
        case .italic: ("*", "*")
        case .strike: ("~~", "~~")
        case .code: ("`", "`")
        case .link: ("[", "](url)")
        case .quote, .heading: ("", "")
        }
    }

    var linePrefix: String? {
        switch self {
        case .quote: "> "
        case .heading: "## "
        default: nil
        }
    }
}

/// The text view, with ⌘B, ⌘I, ⌘E and ⌘K on a hardware keyboard, and images pasted in (the
/// Paste menu or ⌘V) handed to pasteImages instead of the text.
final class MarkdownTextView: UITextView {
    var format: ((MarkdownFormat) -> Void)?
    var pasteImages: (([UIImage]) -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), pasteImages != nil, UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if let pasteImages, UIPasteboard.general.hasImages, let images = UIPasteboard.general.images, !images.isEmpty {
            pasteImages(images)
        } else {
            super.paste(sender)
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        [("b", MarkdownFormat.bold), ("i", .italic), ("e", .code), ("k", .link)].map { key, f in
            let c = UIKeyCommand(title: f.title, image: nil, action: #selector(runFormat(_:)), input: key,
                                 modifierFlags: .command, propertyList: f.title)
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
    }

    @objc private func runFormat(_ c: UIKeyCommand) {
        guard selectedRange.length > 0, let f = MarkdownFormat.allCases.first(where: { $0.title == c.propertyList as? String }) else { return }
        format?(f)
    }
}

enum MarkdownHighlighter {
    private static func rx(_ p: String, _ o: NSRegularExpression.Options = [.anchorsMatchLines]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: o)
    }

    private static let heading = rx(#"^#{1,6} .*$"#)
    private static let bold = rx(#"\*\*[^*\n]+\*\*|__[^_\n]+__"#)
    private static let italic = rx(#"(?<![*\w])\*[^*\n]+\*(?![*\w])|(?<![_\w])_[^_\n]+_(?![_\w])"#)
    private static let strike = rx(#"~~[^~\n]+~~"#)
    private static let code = rx(#"`[^`\n]+`"#)
    private static let fence = rx("```[\\s\\S]*?(```|\\z)", [])
    private static let list = rx(#"^\s*([-*+]|\d+[.)])(?= )"#)
    private static let quote = rx(#"^>.*$"#)
    private static let link = rx(#"\[[^\]\n]+\]\([^)\n]+\)"#)

    /// Restyles the whole text. Replies are short, so a full pass per keystroke is cheap.
    static func apply(to v: UITextView) {
        let s = v.textStorage
        let all = NSRange(location: 0, length: s.length)
        let body = UIFont.preferredFont(forTextStyle: .body)
        let mono = UIFont.monospacedSystemFont(ofSize: body.pointSize * 0.92, weight: .regular)
        let selection = v.selectedRange
        let text = s.string

        s.beginEditing()
        s.setAttributes([.font: body, .foregroundColor: UIColor.label], range: all)
        func each(_ r: NSRegularExpression, _ f: (NSRange) -> Void) {
            r.enumerateMatches(in: text, range: all) { m, _, _ in if let m { f(m.range) } }
        }
        // The syntax characters themselves fade back, so what you see reads as formatted text.
        let marker: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.tertiaryLabel]
        func dim(_ r: NSRange, _ lead: Int, _ trail: Int) {
            s.addAttributes(marker, range: NSRange(location: r.location, length: lead))
            if trail > 0 { s.addAttributes(marker, range: NSRange(location: r.location + r.length - trail, length: trail)) }
        }
        each(heading) { r in
            s.addAttributes([.font: UIFont.systemFont(ofSize: body.pointSize * 1.15, weight: .bold)], range: r)
            dim(r, (text as NSString).substring(with: r).prefix { $0 == "#" }.count, 0)
        }
        each(bold) { s.addAttribute(.font, value: body.withTraits(.traitBold), range: $0); dim($0, 2, 2) }
        each(italic) { s.addAttribute(.font, value: body.withTraits(.traitItalic), range: $0); dim($0, 1, 1) }
        each(strike) { s.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: UIColor.secondaryLabel], range: $0); dim($0, 2, 2) }
        each(list) { r in
            s.addAttributes([.foregroundColor: UIColor.tintColor, .font: body.withTraits(.traitBold)], range: r)
            // Wrapped lines of the item line up under its text, not under the marker
            let width = ((text as NSString).substring(with: r) + " " as NSString).size(withAttributes: [.font: body.withTraits(.traitBold)]).width
            let p = NSMutableParagraphStyle()
            p.headIndent = ceil(width)
            s.addAttribute(.paragraphStyle, value: p, range: (text as NSString).paragraphRange(for: r))
        }
        each(quote) { s.addAttributes([.foregroundColor: UIColor.secondaryLabel, .font: body.withTraits(.traitItalic)], range: $0); dim($0, 1, 0) }
        each(link) { s.addAttribute(.foregroundColor, value: UIColor.link, range: $0) }
        let codeStyle: [NSAttributedString.Key: Any] = [.font: mono, .foregroundColor: UIColor.systemPink, .backgroundColor: UIColor.tertiarySystemFill]
        each(code) { s.addAttributes(codeStyle, range: $0); dim($0, 1, 1) }
        each(fence) { s.addAttributes(codeStyle, range: $0) }
        s.endEditing()

        v.selectedRange = selection
        v.typingAttributes = [.font: body, .foregroundColor: UIColor.label]
    }
}

private extension UIFont {
    func withTraits(_ t: UIFontDescriptor.SymbolicTraits) -> UIFont {
        fontDescriptor.withSymbolicTraits(fontDescriptor.symbolicTraits.union(t)).map { UIFont(descriptor: $0, size: pointSize) } ?? self
    }
}

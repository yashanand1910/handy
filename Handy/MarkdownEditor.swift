import SwiftUI
import UIKit

/// The reply box: a text view that styles Markdown as you type (headings, bold, italic, code,
/// lists, quotes, links) and grows up to a few lines, then scrolls inside.
struct MarkdownEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    /// Set when the text outgrows the box and scrolls inside it.
    var scrollable: Binding<Bool> = .constant(false)
    var maxLines: CGFloat = 6

    /// One line's height: the input's button matches it.
    static var lineHeight: CGFloat { ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight + 16) }

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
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
        if v.text != text {
            v.text = text
            MarkdownHighlighter.apply(to: v)
        }
        if focused != v.isFirstResponder {
            DispatchQueue.main.async { _ = focused ? v.becomeFirstResponder() : v.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 300
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let cap = (uiView.font?.lineHeight ?? 20) * maxLines + 16
        let over = fit.height > cap
        if scrollable.wrappedValue != over { DispatchQueue.main.async { scrollable.wrappedValue = over } }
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
        each(list) { s.addAttributes([.foregroundColor: UIColor.tintColor, .font: body.withTraits(.traitBold)], range: $0) }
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

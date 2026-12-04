import OSLog
import SwiftUI
import UIKit

/// Layout numbers for CI (demo mode): `log show --predicate 'subsystem == "dev.yashanand.handy"'`.
let layoutLog = Logger(subsystem: "dev.yashanand.handy", category: "layout")

/// Shows SwiftUI content as the screen's keyboard accessory, the way Messages hosts its input
/// bar: it sits at the bottom when the keyboard is down, rides on top of the keyboard when
/// it's up, and an interactive dismiss starts tracking at the bar's top edge.
struct KeyboardAccessory<Content: View>: UIViewRepresentable {
    let frame: KeyboardFrame
    let content: Content

    func makeUIView(context: Context) -> AccessoryHost {
        let v = AccessoryHost()
        v.bar.onHeight = { [weak frame] h in frame?.bar = h }
        v.set(AnyView(content))
        return v
    }

    func updateUIView(_ v: AccessoryHost, context: Context) {
        v.set(AnyView(content))
    }

    static func dismantleUIView(_ v: AccessoryHost, coordinator: ()) {
        v.resignFirstResponder()
    }
}

/// A zero-size view that stays first responder while on screen, so its accessory shows.
final class AccessoryHost: UIView {
    let bar = AccessoryBar()
    private var hosting: UIHostingController<AnyView>?

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { bar }

    override init(frame: CGRect) {
        super.init(frame: frame)
        // When the reply box gives up the keyboard, take first responder back so the bar stays.
        NotificationCenter.default.addObserver(self, selector: #selector(editingEnded),
                                               name: UITextView.textDidEndEditingNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ content: AnyView) {
        // The height SwiftUI actually lays out sizes the bar (and the chat's room for it).
        let sized = AnyView(content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak bar] h in
                bar?.contentHeight = h
            })
        if let hosting {
            hosting.rootView = sized
        } else {
            let h = UIHostingController(rootView: sized)
            h.view.backgroundColor = .clear
            h.sizingOptions = .intrinsicContentSize
            bar.embed(h)
            hosting = h
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            DispatchQueue.main.async { [weak self] in
                let ok = self?.becomeFirstResponder() ?? false
                layoutLog.notice("host first responder \(ok)")
            }
        }
    }

    @objc private func editingEnded(_ n: Notification) {
        guard window != nil, let tv = n.object as? UIView, tv.isDescendant(of: bar) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, !self.bar.containsFirstResponder else { return }
            self.becomeFirstResponder()
        }
    }
}

/// The accessory itself: as tall as its SwiftUI content, plus the home indicator's inset
/// while the keyboard is down. Transparent, so the content's glass shows the chat beneath.
final class AccessoryBar: UIView {
    private weak var hosting: UIHostingController<AnyView>?
    private var content: UIView? { hosting?.view }
    /// Its height on screen (content plus home indicator), for the chat's bottom margin.
    var onHeight: ((CGFloat) -> Void)?

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 60))
        autoresizingMask = .flexibleHeight
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError() }

    func embed(_ h: UIHostingController<AnyView>) {
        hosting = h
        let v: UIView = h.view
        addSubview(v)
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: topAnchor),
            v.leadingAnchor.constraint(equalTo: leadingAnchor),
            v.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    var containsFirstResponder: Bool { content.map { Self.firstResponder(in: $0) } ?? false }

    private static func firstResponder(in v: UIView) -> Bool {
        v.isFirstResponder || v.subviews.contains { firstResponder(in: $0) }
    }

    /// The SwiftUI content's laid-out height, reported from inside SwiftUI.
    var contentHeight: CGFloat = 0 {
        didSet {
            layoutLog.notice("bar content height \(self.contentHeight) safe \(self.safeAreaInsets.bottom) frame \(self.frame.debugDescription)")
            guard abs(contentHeight - oldValue) > 0.5 else { return }
            invalidateIntrinsicContentSize()
            report()
        }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: ceil(contentHeight) + safeAreaInsets.bottom)
    }

    private func report() {
        let total = ceil(contentHeight) + safeAreaInsets.bottom
        DispatchQueue.main.async { [weak self] in self?.onHeight?(total) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutLog.notice("bar layout frame \(self.frame.debugDescription) window \(self.window != nil)")
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        invalidateIntrinsicContentSize()
        report()
    }
}

/// How much of the screen's bottom the keyboard (or the docked accessory) covers, so the chat
/// can run full height underneath and still scroll its last message clear of the input.
@MainActor @Observable
final class KeyboardFrame {
    /// The keyboard's top, from keyboard notifications (includes the input when it's up).
    var keyboard: CGFloat = 0
    /// The input's own height, reported by the bar: what's covered when the keyboard is down.
    var bar: CGFloat = 0 { didSet { layoutLog.notice("frame.bar \(self.bar)") } }
    var overlap: CGFloat { max(keyboard, bar) }

    init() {
        NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] n in
            guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let screen = UIScreen.main.bounds.height
            MainActor.assumeIsolated {
                self?.keyboard = max(0, screen - end.minY)
                layoutLog.notice("keyboard frame \(end.debugDescription)")
            }
        }
    }
}

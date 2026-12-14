import SwiftUI

/// The app's two distances, used everywhere so things line up:
/// - margin: from the screen's edge to whatever is on it (text, glass buttons, the reply box,
///   bottom bars). The system's layout margin, the one the bars put their back and menu
///   buttons on: 16 pt on iPhone, 20 on iPad and other wide windows.
/// - gutter: between floating pieces, and from them to a bar or the keyboard.
enum Metrics {
    static let gutter: CGFloat = 8
    static func margin(_ size: UserInterfaceSizeClass?) -> CGFloat { size == .regular ? 20 : 16 }
}

/// The gap between floating pieces (Metrics.gutter)
let gutter = Metrics.gutter

extension View {
    /// The app's margin from the screen's edge (see Metrics)
    func edgeMargin(_ edges: Edge.Set = .horizontal) -> some View { modifier(EdgeMargin(edges: edges)) }
}

private struct EdgeMargin: ViewModifier {
    let edges: Edge.Set
    @Environment(\.horizontalSizeClass) private var size
    func body(content: Content) -> some View { content.padding(edges, Metrics.margin(size)) }
}

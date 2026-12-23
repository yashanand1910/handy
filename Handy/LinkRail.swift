import SwiftUI

/// The chat's links, always at hand: one glass stack per site (Linear, GitHub, marshal, always
/// in that order) floats down the right edge under the bar. Each shows its main item (the
/// branch's, then the live one you talked about: agentd ranks them) with a dot for its status
/// and a count when there's more. A tap opens the main item, a long press opens the panel on
/// that stack. A long press on a row in the panel copies, shares or removes its link.
/// The button under them (or a swipe down on the column) opens every link in the chat, in a
/// glass panel the column morphs into; a tap outside it or a swipe up on its header closes it.
struct LinkRail: View {
    /// What the session is about, ranked by agentd (main one first per site): the stacks
    let main: [URL]
    /// Every link in the chat's text, newest first: the panel lists those that aren't stacked
    let links: [URL]
    @Binding var open: Bool
    /// Stops tracking a link in this session
    let remove: (URL) -> Void
    /// The one site the panel lists (a long press on its stack); nil for every link
    @State private var only: String?
    @Namespace private var glass

    private var other: [URL] {
        let stacked = Set(main.compactMap(LinkCache.item))
        return links.filter { url in LinkCache.item(url).map { !stacked.contains($0) } ?? true }
    }

    var body: some View {
        let stacks = LinkCache.stacks(main)
        ZStack(alignment: .topTrailing) {
            if open {
                // Tapping anywhere else closes it
                Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                    .onTapGesture { toggle(false) }
            }
            // Closer than the container's blend distance: the stacks flow together as one
            // piece of liquid glass, and pull apart and merge as they come and go
            GlassEffectContainer(spacing: 24) {
                if open {
                    panel
                } else {
                    VStack(spacing: gutter) {
                        // By site: a stack whose items change stays the same button
                        ForEach(stacks.map { (LinkCache.site($0[0]) ?? "", $0) }, id: \.0) { site, stack in
                            StackButton(stack: stack) { toggle(true, only: site) }.glassEffectID(site, in: glass)
                                .transition(.scale(0.6).combined(with: .opacity))
                        }
                        Button { toggle(true) } label: {
                            Group {
                                if stacks.isEmpty {
                                    Label("\(other.count)", systemImage: "link").labelStyle(.titleAndIcon)
                                } else {
                                    Image(systemName: "chevron.down")
                                }
                            }
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, stacks.isEmpty ? 12 : 0)
                            .frame(minWidth: 34, minHeight: 34)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .glassEffectID("panel", in: glass)
                        .accessibilityLabel("All links")
                    }
                    .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { if $0.translation.height > 30 { toggle(true) } })
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { f in
                        if Demo.screen != nil {
                            layoutLog.notice("rail minX \(Double(f.minX), format: .fixed(precision: 1)) maxX \(Double(f.maxX), format: .fixed(precision: 1)) minY \(Double(f.minY), format: .fixed(precision: 1))")
                        }
                    }
                    .animation(.smooth(duration: 0.35), value: stacks.map(\.count))
                }
            }
            .overlayPreferenceValue(BadgeKey.self) { badges in
                GeometryReader { proxy in
                    ForEach(badges, id: \.site) { badge in
                        let r = proxy[badge.bounds]
                        BadgeView(badge: badge).frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                            .transition(.scale(0.6).combined(with: .opacity))
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(.top, gutter)
        .edgeMargin(.trailing) // under the bar's buttons, on the same margin
        .sensoryFeedback(.selection, trigger: open)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(only.flatMap { LinkCache.siteNames[$0] } ?? "Links").font(.headline)
                Spacer()
                Button { toggle(false) } label: {
                    Image(systemName: "chevron.up").font(.footnote.weight(.semibold)).frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close links")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
            // Swiping up closes it from the header only: on the list, that's a scroll
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 16).onEnded { if $0.translation.height < -30 { toggle(false) } })
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(LinkCache.stacks(main), id: \.self) { stack in
                        let site = LinkCache.site(stack[0])
                        if only == nil {
                            section(site.flatMap { LinkCache.siteNames[$0] } ?? "", stack)
                        } else if only == site {
                            section(nil, stack)
                        }
                    }
                    if only == nil { section("Links", other) }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 330)
        .frame(maxHeight: 440)
        .fixedSize(horizontal: false, vertical: true)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .glassEffectID("panel", in: glass)
        // Its last link removed: nothing left to show for that site
        .onChange(of: main) { if let only, !main.contains(where: { LinkCache.site($0) == only }) { toggle(false) } }
    }

    @ViewBuilder private func section(_ title: String?, _ urls: [URL]) -> some View {
        if !urls.isEmpty {
            if let title {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 2)
            }
            ForEach(urls, id: \.self) { url in
                Link(destination: url) {
                    LinkLabel(url: url).padding(.horizontal, 10).padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Copy Link", systemImage: "doc.on.doc") { UIPasteboard.general.url = url }
                    ShareLink(item: url)
                    Button("Remove from Session", systemImage: "trash", role: .destructive) { remove(url) }
                }
                .transition(.opacity.combined(with: .scale(0.9)))
            }
        }
    }

    private func toggle(_ to: Bool, only site: String? = nil) {
        if to { only = site }
        withAnimation(.bouncy(duration: 0.45, extraBounce: 0.05)) { open = to }
    }
}

/// One site's stack in the rail: its main item's icon on glass, a dot in its status colour
/// (none while there's nothing to say), and how many it holds when more than one. A tap opens
/// the main item; a long press lists the stack in the panel.
private struct StackButton: View {
    let stack: [URL]
    let list: () -> Void
    @Environment(\.machine) private var machine
    @Environment(\.openURL) private var openURL
    @State private var info: LinkInfo?

    init(stack: [URL], list: @escaping () -> Void) {
        self.stack = stack
        self.list = list
        _info = State(initialValue: LinkCache.cached(stack[0]))
    }

    private var main: URL { stack[0] }

    private var dot: Color? {
        guard let info, !["", "neutral"].contains(info.tone) else { return nil }
        return info.color
    }

    var body: some View {
        Favicon(host: main.host() ?? "", size: 22)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .onTapGesture { openURL(main) }
            .onLongPressGesture(perform: list)
            .glassEffect(.regular.interactive(), in: Circle())
            .anchorPreference(key: BadgeKey.self, value: .bounds) {
                [Badge(site: LinkCache.site(main) ?? "", bounds: $0, dot: dot, count: stack.count)]
            }
            .animation(.smooth(duration: 0.35), value: main)
            .accessibilityLabel(info?.title ?? main.host() ?? "Link")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { openURL(main) }
            .accessibilityAction(named: "List links", list)
            // The main item's status moves (checks finish, a ticket changes hands): read again each
            // minute while the chat is open
            .task(id: main) {
                info = LinkCache.cached(main)
                guard let machine else { return }
                while !Task.isCancelled {
                    if let new = await LinkCache.info(main, on: machine), new != info { info = new }
                    try? await Task.sleep(for: .seconds(61))
                }
            }
    }
}

/// A stack's dot and count, drawn over the rail from outside its glass container: on the
/// button (or in its label) the glass's hover and press bounce covered them, or clipped them
/// and flipped them behind it until it settled
private struct Badge {
    let site: String
    let bounds: Anchor<CGRect>
    let dot: Color?
    let count: Int
}

private struct BadgeKey: PreferenceKey {
    static let defaultValue: [Badge] = []
    static func reduce(value: inout [Badge], nextValue: () -> [Badge]) { value += nextValue() }
}

private struct BadgeView: View {
    let badge: Badge

    var body: some View {
        ZStack {
            if let dot = badge.dot {
                Circle().fill(dot).frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                    .offset(x: 1, y: 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.scale.combined(with: .opacity))
            }
            if badge.count > 1 {
                Text("\(badge.count)").font(.system(size: 10, weight: .bold)).monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(Color(.systemGray), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                    .offset(x: 3, y: -3)
                    .contentTransition(.numericText())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.35), value: badge.dot)
        .animation(.smooth(duration: 0.35), value: badge.count)
    }
}

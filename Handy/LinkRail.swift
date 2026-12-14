import SwiftUI

/// The chat's links, always at hand: one glass stack per site (Linear, GitHub, marshal, always
/// in that order) floats down the right edge under the bar. Each shows its main item (the
/// branch's, then the live one you talked about: agentd ranks them) with a dot for its status
/// and a count when there's more. A tap opens the main item, a long press lists the whole stack.
/// The button under them (or a swipe down on the column) opens every link in the chat, in a
/// glass panel the column morphs into; a tap outside it or a swipe up on its header closes it.
struct LinkRail: View {
    /// What the session is about, ranked by agentd (main one first per site): the stacks
    let main: [URL]
    /// Every link in the chat's text, newest first: the panel lists those that aren't stacked
    let links: [URL]
    @Binding var open: Bool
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
                            StackButton(stack: stack).glassEffectID(site, in: glass)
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(.top, gutter)
        .edgeMargin(.trailing) // under the bar's buttons, on the same margin
        .sensoryFeedback(.selection, trigger: open)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Links").font(.headline)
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
                        section(LinkCache.site(stack[0]).flatMap { LinkCache.siteNames[$0] } ?? "", stack)
                    }
                    section("Links", other)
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
    }

    @ViewBuilder private func section(_ title: String, _ urls: [URL]) -> some View {
        if !urls.isEmpty {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 2)
            ForEach(urls, id: \.self) { url in
                Link(destination: url) {
                    LinkLabel(url: url).padding(.horizontal, 10).padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func toggle(_ to: Bool) {
        withAnimation(.bouncy(duration: 0.45, extraBounce: 0.05)) { open = to }
    }
}

/// One site's stack in the rail: its main item's icon on glass, a dot in its status colour
/// (none while there's nothing to say), and how many it holds when more than one. A tap opens
/// the main item; a long press lists the stack, main first, each with its status.
private struct StackButton: View {
    let stack: [URL]
    @Environment(\.machine) private var machine
    @Environment(\.openURL) private var openURL
    @State private var info: LinkInfo?
    /// Bumped as the rest of the stack's statuses arrive, so the menu shows them
    @State private var loaded = 0

    init(stack: [URL]) {
        self.stack = stack
        _info = State(initialValue: LinkCache.cached(stack[0]))
    }

    private var main: URL { stack[0] }

    private var dot: Color? {
        guard let info, !["", "neutral"].contains(info.tone) else { return nil }
        return info.color
    }

    var body: some View {
        Menu {
            let _ = loaded // the menu is built from the cache: rebuilt as statuses come in
            ForEach(stack, id: \.self) { LinkMenuItem(url: $0) }
            Divider()
            Button("Copy Link", systemImage: "doc.on.doc") { UIPasteboard.general.url = main }
            ShareLink(item: main)
        } label: {
            // The dot and count are the label's, so they draw over the glass (put on the
            // button, the glass covered them)
            Favicon(host: main.host() ?? "", size: 22)
                .frame(width: 44, height: 44)
                .overlay(alignment: .bottomTrailing) {
                    if let dot {
                        Circle().fill(dot).frame(width: 10, height: 10)
                            .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                            .offset(x: 1, y: 1)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if stack.count > 1 {
                        Text("\(stack.count)").font(.system(size: 10, weight: .bold)).monospacedDigit()
                            .foregroundStyle(.white)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Color(.systemGray), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                            .offset(x: 3, y: -3)
                            .contentTransition(.numericText())
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .contentShape(Circle())
        } primaryAction: {
            openURL(main)
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .animation(.smooth(duration: 0.35), value: dot)
        .animation(.smooth(duration: 0.35), value: stack.count)
        .animation(.smooth(duration: 0.35), value: main)
        .accessibilityLabel(info?.title ?? main.host() ?? "Link")
        .accessibilityHint(stack.count > 1 ? "Touch and hold for \(stack.count - 1) more" : "")
        // The rest of the stack once, for its menu
        .task(id: stack) {
            guard let machine else { return }
            for url in stack.dropFirst() where LinkCache.cached(url) == nil {
                _ = await LinkCache.info(url, on: machine)
                loaded += 1
            }
        }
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

import SwiftUI

/// The chat's links, always at hand: the PRs, tickets and runs it mentions float down the
/// right edge under the bar, as glass buttons with their site's icon and a dot for their status.
/// The button under them (or a swipe down on the column) opens every link in the chat, in a
/// glass panel the column morphs into; a tap outside it or a swipe up closes it.
struct LinkRail: View {
    /// Every link in the chat, newest first
    let links: [URL]
    @Binding var open: Bool
    @Namespace private var glass

    /// The newest three things with a status, one button each (a PR's page and files are one)
    private var major: [URL] {
        var seen = Set<String>()
        return Array(links.filter { url in LinkCache.item(url).map { seen.insert($0).inserted } ?? false }.prefix(3))
    }

    private var tracked: [URL] { links.filter(LinkCache.tracked) }
    private var other: [URL] { links.filter { !LinkCache.tracked($0) } }

    var body: some View {
        let major = self.major
        ZStack(alignment: .topTrailing) {
            if open {
                // Tapping anywhere else closes it
                Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                    .onTapGesture { toggle(false) }
            }
            GlassEffectContainer(spacing: 10) {
                if open {
                    panel
                } else {
                    VStack(spacing: 10) {
                        ForEach(major, id: \.self) { url in
                            RailButton(url: url).glassEffectID(url.absoluteString, in: glass)
                        }
                        Button { toggle(true) } label: {
                            Group {
                                if major.isEmpty {
                                    Label("\(links.count)", systemImage: "link").labelStyle(.titleAndIcon)
                                } else {
                                    Image(systemName: "chevron.down")
                                }
                            }
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, major.isEmpty ? 12 : 0)
                            .frame(minWidth: 34, minHeight: 34)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .glassEffectID("panel", in: glass)
                        .accessibilityLabel("All links")
                    }
                    .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { if $0.translation.height > 30 { toggle(true) } })
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(.top, 6)
        .padding(.trailing, 14)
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
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    section("Status", tracked)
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
        .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { if $0.translation.height < -40 { toggle(false) } })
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

/// One thing with a status in the rail: its site's icon on glass, a dot in its state's colour
/// (none while there's nothing to say), and its title and status on a long press.
private struct RailButton: View {
    let url: URL
    @Environment(\.machine) private var machine
    @State private var info: LinkInfo?

    init(url: URL) {
        self.url = url
        _info = State(initialValue: LinkCache.cached(url))
    }

    private var dot: Color? {
        guard let info, !["", "neutral"].contains(info.tone) else { return nil }
        return info.color
    }

    var body: some View {
        Link(destination: url) {
            Favicon(host: url.host() ?? "", size: 22)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .overlay(alignment: .bottomTrailing) {
            if let dot {
                Circle().fill(dot).frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                    .offset(x: 1, y: 1)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.35), value: dot)
        .contextMenu {
            Button("Copy Link", systemImage: "doc.on.doc") { UIPasteboard.general.url = url }
            ShareLink(item: url)
        } preview: {
            LinkLabel(url: url).padding(14).frame(width: 320).environment(\.machine, machine)
        }
        .accessibilityLabel(info?.title ?? url.host() ?? "Link")
        // A status moves (checks finish, a ticket changes hands): read again each minute
        // while the chat is open
        .task(id: url) {
            guard let machine else { return }
            while !Task.isCancelled {
                if let new = await LinkCache.info(url, on: machine), new != info { info = new }
                try? await Task.sleep(for: .seconds(61))
            }
        }
    }
}

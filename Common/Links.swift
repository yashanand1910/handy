import SwiftUI

extension EnvironmentValues {
    /// The machine the chat is on, for anything in it that fetches from agentd
    @Entry var machine: Host? = nil
}

/// What agentd knows about a link: a GitHub PR, issue or run, a Linear ticket or a marshal
/// integration, with its status. Kind "" is any other link.
struct LinkInfo: Codable, Hashable {
    let kind: String
    let title: String
    let state: String
    let tone: String
    let detail: String

    var color: Color {
        switch tone {
        case "good": .green
        case "bad": .red
        case "busy": .orange
        case "done": .purple
        default: .secondary
        }
    }
}

/// Icons and statuses, kept across chats: cards redraw often, and a status is read again
/// after a minute.
@MainActor enum LinkCache {
    static let icons = NSCache<NSString, UIImage>()
    /// The machine of the chat on screen, for icons in message text (which is styled once,
    /// with no view environment). Any machine will do: each fetches the same icons.
    static var source: Host?
    private static var infos: [String: (info: LinkInfo, at: Date)] = [:]
    private static var found: [String: [URL]] = [:]

    static func icon(_ host: String, on machine: Host) async -> UIImage? {
        if let hit = icons.object(forKey: host as NSString) { return hit }
        guard let data = try? await API(host: machine).favicon(host), let image = UIImage(data: data) else { return nil }
        icons.setObject(image, forKey: host as NSString)
        return image
    }

    static func cached(_ url: URL) -> LinkInfo? { infos[url.absoluteString]?.info }

    static func info(_ url: URL, on machine: Host) async -> LinkInfo? {
        if let hit = infos[url.absoluteString], Date().timeIntervalSince(hit.at) < 60 { return hit.info }
        guard let info = try? await API(host: machine).link(url) else { return cached(url) }
        infos[url.absoluteString] = (info, Date())
        return info
    }

    /// Every distinct web link in a text, in order. Found once per text.
    static func links(in text: String) -> [URL] {
        if let hit = found[text] { return hit }
        var out: [URL] = []
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let url = m.url, ["http", "https"].contains(url.scheme), !out.contains(url) { out.append(url) }
            }
        }
        if found.count > 1000 { found.removeAll() }
        found[text] = out
        return out
    }

    /// The thing a link is about when agentd reads its status: a PR, issue or run, a Linear
    /// ticket, a marshal integration. Two links to one PR (its page, its files) share it.
    static func item(_ url: URL) -> String? {
        let p = url.path().split(separator: "/").map(String.init)
        switch url.host()?.replacingOccurrences(of: "www.", with: "") {
        case "github.com":
            if p.count >= 4, ["pull", "issues"].contains(p[2]) { return "github/" + p[0..<4].joined(separator: "/") }
            if p.count >= 4, p[2] == "actions", p[3] == "runs", p.count >= 5 { return "github/" + p[0..<5].joined(separator: "/") }
        case "linear.app":
            if p.count >= 3, p[1] == "issue" { return "linear/" + p[2].uppercased() }
        case "marshal.cedana.ai":
            if p.count >= 2, p[0] == "integrations" { return "marshal/" + p[1].uppercased() }
        default: break
        }
        return nil
    }

    static func tracked(_ url: URL) -> Bool { item(url) != nil }

    /// What two links to one thing share: its item, else the link itself
    static func key(_ url: URL) -> String { item(url) ?? url.absoluteString }

    /// A few characters for a chip: a ticket's id, a PR's or issue's number, "Run"
    static func short(_ url: URL) -> String {
        guard let item = item(url) else { return url.host() ?? "Link" }
        if item.hasPrefix("linear/") || item.hasPrefix("marshal/") { return String(item.split(separator: "/")[1]) }
        if item.contains("/actions/runs/") { return "Run" }
        return "#" + (item.split(separator: "/").last.map(String.init) ?? "")
    }

    /// Which stack a link joins: one per site whose status agentd reads, nil for any other link
    static func site(_ url: URL) -> String? {
        guard let item = item(url) else { return nil }
        return String(item.prefix { $0 != "/" })
    }

    static let siteNames = ["linear": "Linear", "github": "GitHub", "marshal": "Marshal"]

    /// The links in stacks, one per site, always in the same order (Linear, GitHub, marshal),
    /// each in the order given: agentd's ranking puts the main one first. A PR's page and its
    /// files are one.
    static func stacks(_ urls: [URL]) -> [[URL]] {
        var seen = Set<String>()
        let distinct = urls.filter { url in item(url).map { seen.insert($0).inserted } ?? false }
        return ["linear", "github", "marshal"].map { site in distinct.filter { self.site($0) == site } }.filter { !$0.isEmpty }
    }

    /// A site's icon at menu size, in its own colours (a menu would tint it otherwise)
    static func menuIcon(_ host: String) -> UIImage? {
        guard let icon = icons.object(forKey: host as NSString) else { return nil }
        let side: CGFloat = 22
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: side, height: side), cornerRadius: 5).addClip()
            icon.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }.withRenderingMode(.alwaysOriginal)
    }
}

/// A site's icon at the start of a link in message text. Its view loads the icon from the
/// chat's machine and fades it in; the text's layout already holds its place.
final class FaviconAttachment: NSTextAttachment {
    var host = ""

    /// The icon and a thin space, both part of the link (tapping the icon opens it).
    static func string(host: String, url: URL, font: UIFont) -> NSAttributedString {
        let a = FaviconAttachment(data: nil, ofType: nil)
        a.host = host
        let side = round(font.capHeight * 1.5)
        a.bounds = CGRect(x: 0, y: (font.capHeight - side) / 2, width: side, height: side)
        let s = NSMutableAttributedString(attachment: a)
        s.append(NSAttributedString(string: "\u{2009}", attributes: [.font: font]))
        s.addAttribute(.link, value: url, range: NSRange(location: 0, length: s.length))
        return s
    }

    override func viewProvider(for parentView: UIView?, location: any NSTextLocation, textContainer: NSTextContainer?) -> NSTextAttachmentViewProvider? {
        FaviconProvider(textAttachment: self, parentView: parentView, textLayoutManager: textContainer?.textLayoutManager, location: location)
    }
}

final class FaviconProvider: NSTextAttachmentViewProvider {
    override func loadView() {
        let host = (textAttachment as? FaviconAttachment)?.host ?? ""
        let image = UIImageView(frame: CGRect(origin: .zero, size: textAttachment?.bounds.size ?? .zero))
        image.contentMode = .scaleAspectFit
        image.layer.cornerRadius = image.frame.height * 0.22
        image.layer.cornerCurve = .continuous
        image.clipsToBounds = true
        view = image
        MainActor.assumeIsolated {
            if let hit = LinkCache.icons.object(forKey: host as NSString) {
                image.image = hit
                return
            }
            image.image = UIImage(systemName: "link")
            image.tintColor = .link
            Task { @MainActor in
                guard let machine = LinkCache.source, let icon = await LinkCache.icon(host, on: machine) else { return }
                UIView.transition(with: image, duration: 0.3, options: .transitionCrossDissolve) { image.image = icon }
            }
        }
    }
}

/// A site's icon, from the chat's machine (which fetched it); a globe until it's in, or
/// where there's no machine to ask (a notification).
struct Favicon: View {
    let host: String
    var size: CGFloat = 22
    @Environment(\.machine) private var machine
    @State private var image: UIImage?

    init(host: String, size: CGFloat = 22) {
        self.host = host
        self.size = size
        _image = State(initialValue: LinkCache.icons.object(forKey: host as NSString))
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .transition(.opacity)
            } else {
                Image(systemName: "globe").foregroundStyle(.secondary).transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .animation(.smooth(duration: 0.35), value: image)
        .task(id: host) {
            guard image == nil, let machine else { return }
            image = await LinkCache.icon(host, on: machine)
        }
    }
}

/// A link's icon, title and status (or its path): the card in a reply and the row in Links.
struct LinkLabel: View {
    let url: URL
    @Environment(\.machine) private var machine
    @State private var info: LinkInfo?

    init(url: URL) {
        self.url = url
        _info = State(initialValue: LinkCache.cached(url))
    }

    private var known: LinkInfo? { info?.kind.isEmpty == false ? info : nil }

    var body: some View {
        HStack(spacing: 10) {
            Favicon(host: url.host() ?? "", size: 24).frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(known?.title ?? url.host() ?? url.absoluteString)
                    .font(.subheadline.weight(.medium)).lineLimit(1)
                    .foregroundStyle(.primary)
                    .contentTransition(.opacity)
                Group {
                    if let known, !known.state.isEmpty || !known.detail.isEmpty {
                        HStack(spacing: 4) {
                            if !known.state.isEmpty {
                                Text(known.state).fontWeight(.semibold).foregroundStyle(known.color)
                            }
                            if !known.state.isEmpty && !known.detail.isEmpty { Text("·").foregroundStyle(.secondary) }
                            if !known.detail.isEmpty { Text(known.detail).foregroundStyle(.secondary) }
                        }
                        .transition(.opacity)
                    } else {
                        Text(url.path().isEmpty || url.path() == "/" ? url.absoluteString : url.path())
                            .foregroundStyle(.secondary).truncationMode(.middle)
                            .transition(.opacity)
                    }
                }
                .font(.caption).lineLimit(1)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.tertiary)
        }
        .animation(.smooth(duration: 0.35), value: info)
        .task(id: url) {
            guard let machine, LinkCache.tracked(url) else { return }
            let new = await LinkCache.info(url, on: machine)
            if new != info { info = new }
        }
    }
}

/// A link from Claude's reply, to open in the browser. Its icon and status come from the
/// chat's machine, never from the phone: text Claude writes can come from a web page or file
/// it read, so the phone loading a URL just because it appeared would let that text send
/// data out (or track you) unasked.
struct LinkCard: View {
    let url: URL

    var body: some View {
        Link(destination: url) {
            LinkLabel(url: url)
                .padding(10)
                .frame(height: 56)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// A link in a menu: its title (a ticket's or PR's, else a few characters), its status under
/// it, its site's icon. Read from the cache: whoever shows the menu loads the statuses.
struct LinkMenuItem: View {
    let url: URL
    @Environment(\.openURL) private var openURL

    var body: some View {
        let info = LinkCache.cached(url).flatMap { $0.kind.isEmpty ? nil : $0 }
        Button { openURL(url) } label: {
            Label {
                Text(info?.title ?? LinkCache.short(url))
                let status = [info?.state ?? "", info?.detail ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
                if !status.isEmpty { Text(status) }
            } icon: {
                if let icon = LinkCache.menuIcon(url.host() ?? "") { Image(uiImage: icon) } else { Image(systemName: "link") }
            }
        }
    }
}

/// A session's links in its row: each site's icon, overlapping (Linear, GitHub, marshal), with a
/// dot for its main item's status, and the main ticket's id. A tap opens a menu with a section
/// per site, main item first. Plain, not glass: a list cell clips glass.
struct LinkCluster: View {
    let stacks: [[URL]]
    @Environment(\.machine) private var machine
    @State private var infos: [URL: LinkInfo] = [:]

    init(links: [URL]) {
        stacks = LinkCache.stacks(links)
        var known: [URL: LinkInfo] = [:]
        for url in stacks.joined() { known[url] = LinkCache.cached(url) }
        _infos = State(initialValue: known)
    }

    private func dot(_ url: URL) -> Color? {
        guard let info = infos[url], !["", "neutral"].contains(info.tone) else { return nil }
        return info.color
    }

    var body: some View {
        Menu {
            ForEach(stacks, id: \.self) { stack in
                Section(LinkCache.site(stack[0]).flatMap { LinkCache.siteNames[$0] } ?? "") {
                    ForEach(stack, id: \.self) { LinkMenuItem(url: $0) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                HStack(spacing: -5) {
                    ForEach(stacks.map { (LinkCache.site($0[0]) ?? "", $0) }, id: \.0) { _, stack in
                        Favicon(host: stack[0].host() ?? "", size: 16)
                            .clipShape(Circle())
                            .padding(1.5)
                            .background(Circle().fill(Color(.systemBackground)))
                            .overlay(alignment: .bottomTrailing) {
                                if let dot = dot(stack[0]) {
                                    Circle().fill(dot).frame(width: 6, height: 6).offset(x: 1, y: 1).transition(.scale)
                                }
                            }
                    }
                }
                if let main = stacks.first?.first {
                    Text(LinkCache.short(main)).monospacedDigit()
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(dot(main) ?? .secondary)
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, 7)
            .padding(.vertical, 2)
            .background(Color(.tertiarySystemFill), in: Capsule())
            .contentShape(Capsule())
        }
        .menuOrder(.fixed)
        .buttonStyle(.borderless)
        .animation(.smooth(duration: 0.35), value: infos)
        .accessibilityLabel("Links")
        // Mains first (their dots), then the rest for the menu
        .task(id: stacks) {
            guard let machine else { return }
            for url in stacks.compactMap(\.first) + stacks.flatMap({ $0.dropFirst() }) {
                if let info = await LinkCache.info(url, on: machine), infos[url] != info { infos[url] = info }
            }
        }
    }
}

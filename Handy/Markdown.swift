import LinkPresentation
import SwiftUI
import Textual

/// Claude's replies: full Markdown (headings, lists, tables, images, highlighted code), with
/// cards for the links it mentions.
struct RichText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The inner style wins, so the code block card goes before the GitHub preset
            StructuredText(markdown: text)
                .textual.codeBlockStyle(CardCodeBlock())
                .textual.structuredTextStyle(.gitHub)
                .textual.textSelection(.enabled)
            ForEach(Self.links(in: text), id: \.self) { LinkCard(url: $0) }
        }
    }

    /// Up to three distinct web links, for preview cards.
    static func links(in text: String) -> [URL] {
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

/// A code block as a card: language and copy button on top, code scrolling sideways below.
struct CardCodeBlock: StructuredText.CodeBlockStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(configuration.languageHint ?? "code")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                CopyButton { configuration.codeBlock.copyToPasteboard() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill))
            Overflow {
                configuration.label
                    .textual.lineSpacing(.fontScaled(0.225))
                    .textual.fontScale(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                    .monospaced()
                    .padding(12)
            }
        }
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(.separator).opacity(0.5)))
        .textual.blockSpacing(.init(top: 4, bottom: 16))
    }
}

struct CopyButton: View {
    let copy: () -> Void
    @State private var copied = false

    var body: some View {
        Button {
            copy()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
        .animation(.snappy, value: copied)
    }
}

/// A link's page title and icon, fetched once per URL.
struct LinkCard: View {
    let url: URL
    @State private var meta: Meta?

    @MainActor private static var cache: [URL: Meta] = [:]

    struct Meta {
        var title: String?
        var icon: UIImage?
    }

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 10) {
                Group {
                    if let icon = meta?.icon {
                        Image(uiImage: icon).resizable().scaledToFill()
                    } else {
                        Image(systemName: "globe").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(meta?.title ?? url.host() ?? url.absoluteString)
                        .font(.subheadline.weight(.medium)).lineLimit(2)
                        .foregroundStyle(.primary)
                    Text(url.host() ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .task(id: url) { await load() }
    }

    private func load() async {
        if let m = Self.cache[url] { meta = m; return }
        let md: LPLinkMetadata? = await withCheckedContinuation { c in
            let p = LPMetadataProvider()
            p.timeout = 8
            p.startFetchingMetadata(for: url) { md, _ in c.resume(returning: md) }
        }
        var m = Meta(title: md?.title)
        if let provider = md?.iconProvider ?? md?.imageProvider {
            m.icon = await withCheckedContinuation { c in
                provider.loadObject(ofClass: UIImage.self) { obj, _ in c.resume(returning: obj as? UIImage) }
            }
        }
        Self.cache[url] = m
        withAnimation(.easeOut) { meta = m }
    }
}

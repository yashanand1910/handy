import SwiftUI

/// Marks where unread messages start.
struct NewDivider: View {
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(.tint).frame(height: 1)
            Text("New").font(.caption.weight(.semibold)).foregroundStyle(.tint)
            Rectangle().fill(.tint).frame(height: 1)
        }
        .padding(.vertical, 4)
    }
}

struct OutgoingView: View {
    let item: Outgoing
    let retry: () -> Void
    let remove: () -> Void

    // Laid out exactly like the message it becomes (same bubble, same margins), so landing
    // in the transcript swaps one for the other with nothing moving. Only failure adds a line.
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 48)
                UserBubble(text: item.text, failed: failed) {
                    if case .failed(let why) = item.phase { Text(why) }
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                }
                    .opacity(item.phase == .sending ? 0.6 : 1)
                    .animation(motion, value: item.phase)
            }
            if case .failed(let why) = item.phase {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                    Text("Not sent").help(why)
                    Button("Retry", action: retry)
                    Button("Delete", role: .destructive, action: remove)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .buttonStyle(.borderless)
            }
        }
    }

    private var failed: Bool {
        if case .failed = item.phase { return true }
        return false
    }
}

struct RowView: View {
    let row: Row
    /// What this message asks you (Claude's last one, when it asks something), and your picks
    var asks: Asks? = nil
    var picks: Binding<[Int: Set<Int>]> = .constant([:])
    /// And what you typed under the questions that have no choices
    var answers: Binding<[Int: String]> = .constant([:])

    var body: some View {
        switch row.role {
        case "user":
            HStack {
                Spacer(minLength: 48)
                UserBubble(text: row.messages[0].text) {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.messages[0].text }
                }
            }
        case "tools":
            ToolsView(tools: row.messages)
        case "error":
            // Claude Code's own line (an API error that ended the turn): what went wrong, in a word
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(apiErrorLine(row.messages[0].text)).foregroundStyle(.secondary).lineLimit(3)
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.messages[0].text }
            }
        default:
            RichText(text: row.messages[0].text, asks: asks, ask: asks.map(chips))
                .messageMenu(behind: Color.clear.contentShape(.rect)) {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.messages[0].text }
                }
        }
    }
}

extension RowView {
    /// One question's choices, for RichText to put under the paragraph that asks it. The chat
    /// scrolls to them by "ask-<question>".
    fileprivate func chips(_ asks: Asks) -> (Int, Bool) -> AnyView {
        { i, labelled in
            AnyView(AskChips(question: asks.questions[i], labelled: labelled,
                             chosen: Binding(get: { picks.wrappedValue[i] ?? [] },
                                             set: { picks.wrappedValue[i] = $0.isEmpty ? nil : $0 }),
                             answer: Binding(get: { answers.wrappedValue[i] ?? "" },
                                             set: { answers.wrappedValue[i] = $0.isEmpty ? nil : $0 }))
                .id("ask-\(i)")
                .transition(.opacity))
        }
    }
}

/// Your message, formatted like Claude's: light grey (dark grey in dark mode), red when it
/// couldn't be sent. Pasted photos (their paths on lines of their own) show as thumbnails
/// above it, not as text. `menu` opens on a long-press of the photos or of the bubble anywhere
/// but on its words (pressing those selects them).
struct UserBubble<Menu: View>: View {
    let text: String
    var failed = false
    @ViewBuilder let menu: () -> Menu

    var body: some View {
        let (words, photos) = PhotoThumb.split(text)
        VStack(alignment: .trailing, spacing: 4) {
            if !photos.isEmpty {
                // One photo large; several as a grid of squares, three to a row
                let side: CGFloat = photos.count == 1 ? 160 : 88
                Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                    ForEach(Array(stride(from: 0, to: photos.count, by: 3)), id: \.self) { i in
                        GridRow {
                            ForEach(photos[i..<min(i + 3, photos.count)], id: \.self) { PhotoThumb(name: $0, side: side) }
                        }
                    }
                }
                .contextMenu(menuItems: menu)
            }
            if !words.isEmpty {
                RichText(text: keepingLineBreaks(words), links: false, color: failed ? .white : nil)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .messageMenu(behind: RoundedRectangle(cornerRadius: 20, style: .continuous).fill(failed ? Color.red : Color(.systemGray5)),
                                 items: menu)
            }
        }
    }
}

extension View {
    /// A message's long-press menu, from the layer behind it (`behind`, drawn there too). Its
    /// text sits on top and takes a long-press on its words to select them (a .contextMenu on
    /// the whole message took it instead); it lets every other touch through to here
    /// (MessageTextView). What lifts is the message as drawn, at its size.
    func messageMenu<Back: View, Items: View>(behind back: Back, @ViewBuilder items: @escaping () -> Items) -> some View {
        MessageMenu(content: self, back: back, items: items)
    }
}

/// A view, not a ViewModifier: a modifier's `content` is a placeholder that draws nothing
/// outside the modifier's own body, and a context menu's preview is outside it (the lifted
/// message came out as an empty bubble).
private struct MessageMenu<Content: View, Back: View, Items: View>: View {
    let content: Content
    let back: Back
    let items: () -> Items
    @State private var size = CGSize.zero

    var body: some View {
        content
            .background {
                back.contextMenu(menuItems: items) {
                    // Its text as plain SwiftUI (BlockView), in case a text view doesn't draw there
                    // At its own height (plain text sets a little tighter than the text view), up
                    // to what a preview can show
                    content.environment(\.lifted, true).background { back }
                        .frame(width: size.width)
                        .frame(maxHeight: 480, alignment: .top)
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
    }
}

/// A pasted photo in a sent message, fetched from the chat's machine. A square from the
/// start, so loading only fades the picture in and nothing around it moves.
struct PhotoThumb: View {
    let name: String
    let side: CGFloat
    @Environment(\.machine) private var machine
    @State private var image: UIImage?
    /// Shared across bubbles and chats: a photo is fetched once
    private static let cache = NSCache<NSString, UIImage>()

    private static let pattern = /^\/\S+\/\.local\/state\/agentd\/uploads\/(photo-[\w.-]+\.jpg)$/

    /// The message's text, and the file names of its photos (lines that are an upload's path)
    static func split(_ text: String) -> (String, [String]) {
        var words: [Substring] = [], photos: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let m = line.trimmingCharacters(in: .whitespaces).wholeMatch(of: pattern) { photos.append(String(m.1)) } else { words.append(line) }
        }
        return (words.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), photos)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Color(.systemGray5)
            .frame(width: side, height: side)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill().transition(.opacity)
                }
            }
            .clipShape(shape)
            .animation(motion, value: image)
            .accessibilityLabel("Photo")
            .task(id: name) {
                let key = ((machine?.name ?? "") + "/" + name) as NSString
                if let hit = Self.cache.object(forKey: key) { image = hit; return }
                guard let machine, let data = try? await API(host: machine).photo(name),
                      let full = UIImage(data: data) else { return }
                let thumb = await full.byPreparingThumbnail(ofSize: CGSize(width: side * 3, height: side * 3 * full.size.height / max(full.size.width, 1))) ?? full
                Self.cache.setObject(thumb, forKey: key)
                image = thumb
            }
    }
}

/// Finished tool calls ("Bash: Run tests") folded into "N steps", expandable. Colours follow
/// TaskState everywhere: finished steps are done (grey), whether one or many.
struct ToolsView: View {
    let tools: [Message]
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                // A single step has nothing to unfold (not .disabled: that would grey it twice)
                if tools.count > 1 { withAnimation(motion) { open.toggle() } }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: TaskState.done.symbol).foregroundStyle(TaskState.done.tint)
                        .frame(width: 14, alignment: .trailing)
                    Text(tools.count == 1 ? tools[0].text : "\(tools.count) steps · \(tools.last?.text ?? "")")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if tools.count > 1 {
                        Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .font(.caption)
                .foregroundStyle(TaskState.done.color)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            if open {
                // Under the pill's tick and text: same 10pt inset, 14pt column, 6pt gap
                Timeline(items: TimelineItem.steps(tools, running: false), column: 14, spacing: 6)
                    .padding(.leading, 10).padding(.top, 2)
                    .transition(.unfold)
            }
        }
        // Unfolding pushes the chat below down; the steps show only as the row makes room
        .clipped()
    }

}

/// One step or todo in a Timeline.
struct TimelineItem: Identifiable {
    let id: String
    let text: String
    let state: TaskState
    /// How long it took, in seconds, once done; and since when it has been running (unix seconds)
    var took: Int? = nil
    var since: Int? = nil

    /// Tool steps: all done, but the last while it runs. A step took until the next one began.
    static func steps(_ tools: [Message], running: Bool) -> [TimelineItem] {
        tools.enumerated().map { i, t in
            let active = running && i == tools.count - 1
            var took: Int? = nil
            if !active, i + 1 < tools.count, let a = t.at, let b = tools[i + 1].at { took = b - a }
            return TimelineItem(id: t.id, text: t.text, state: active ? .active : .done, took: took, since: active ? t.at : nil)
        }
    }

    static func todos(_ todos: [Todo]) -> [TimelineItem] {
        todos.enumerated().map { i, t in TimelineItem(id: "\(i)", text: t.text, state: TaskState(t.status)) }
    }
}

/// Steps and todos as a timeline: a marker per item (a green tick when done, a pulsing ring
/// while active, a hollow circle before it starts) joined by a thin line, then the text.
struct Timeline: View {
    let items: [TimelineItem]
    /// The heading's icon column and its gap to the text: markers sit right-aligned in that
    /// column and the text starts where the heading's text does.
    var column: CGFloat = 15
    var spacing: CGFloat = 8
    private let glyph: CGFloat = 13 // a caption-size marker
    private let gap: CGFloat = 9
    /// Rows slide in from the left one after another, quick and slight, so a long list
    /// unfolds in place instead of sweeping over what's around it.
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                let last = i == items.count - 1
                HStack(alignment: .firstTextBaseline, spacing: spacing) {
                    Image(systemName: item.state.symbol)
                        .foregroundStyle(item.state.tint)
                        .symbolEffect(.pulse, isActive: item.state == .active)
                        .frame(width: column, alignment: .trailing)
                    Text(item.text)
                        .foregroundStyle(item.state == .active ? AnyShapeStyle(.primary) : AnyShapeStyle(item.state.color))
                        .fontWeight(item.state == .active ? .semibold : .regular)
                        .lineLimit(2)
                    // How long: ticking while it runs, then what it took (not the instant ones)
                    if item.state == .active, let since = item.since {
                        Spacer(minLength: 6)
                        Elapsed(since: since)
                    } else if let took = item.took, took > 0 {
                        Spacer(minLength: 6)
                        Text(spanText(took)).monospacedDigit().foregroundStyle(.tertiary)
                    }
                }
                .font(.caption)
                .opacity(revealed ? 1 : 0)
                .offset(x: revealed ? 0 : -8)
                .animation(.smooth(duration: 0.2).delay(0.03 + min(Double(i) * 0.02, 0.12)), value: revealed)
                .padding(.bottom, last ? 0 : gap)
                // The line down to the next marker
                .background(alignment: .topLeading) {
                    if !last {
                        Capsule().fill(.quaternary)
                            .frame(width: 1.5)
                            .padding(.top, glyph + 3)
                            .padding(.bottom, 1)
                            .padding(.leading, column - glyph / 2 - 0.75) // under the marker's centre
                    }
                }
            }
        }
        .animation(motion, value: items.map(\.state))
        .onAppear { revealed = true }
    }
}

extension AnyTransition {
    /// For a list that unfolds inside a container that clips it: its rows animate themselves
    /// in (Timeline); going away, it stays (fading) for the whole fold, cut off at the
    /// container's edge as it shrinks, instead of vanishing before the container has moved.
    static var unfold: AnyTransition {
        .asymmetric(insertion: .identity, removal: .opacity)
    }
}

/// An API error as one readable line: the provider's own message if it sent one, else the first
/// line without its "API Error:" and the gateway's details ("Server is temporarily limiting
/// requests (not your usage limit)").
func apiErrorLine(_ text: String) -> String {
    if let m = text.firstMatch(of: /"message":"([^"]+)"/), !m.1.contains("{") { return String(m.1) }
    var line = String(text.split(separator: "\n").first ?? "")
    line = line.replacingOccurrences(of: "API Error: ", with: "")
    if let cut = line.range(of: " · ") { line = String(line[..<cut.lowerBound]) }
    if let cut = line.range(of: " litellm.") { line = String(line[..<cut.lowerBound]) }
    return line.isEmpty ? "The request failed" : String(line.prefix(200))
}

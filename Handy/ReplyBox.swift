import SwiftUI

/// The one motion for everything in a chat (messages, scrolling, the input, the task strip,
/// the queue), so changes that happen together move together.
/// (`-demo slow` runs it six times slower, so CI's frames catch it mid-flight.)
let motion = Animation.smooth(duration: Demo.screen == "slow" || Demo.screen == "opmotion" ? 2.1 : 0.35)

/// The text box and its round button, as used by the chat and New session. One line of text
/// is exactly as tall as the button, so the two read as a pair.
///
/// Collapsed (the chat's input put away), it's the same box one line tall and full width: the
/// text stays where it is and the lines below its first are cut off as it shrinks, the button
/// leaves, and a chevron says it opens again. One view, so it all moves as one.
struct ReplyBox<Icon: View>: View {
    @Binding var text: String
    @Binding var focused: Bool
    let placeholder: String
    let enabled: Bool
    let label: String
    var collapsed = false
    var expand: () -> Void = {}
    /// Photos pasted into the box, and the machine they upload to; nil takes no photos
    var photos: Binding<[Photo]>? = nil
    var host: Host? = nil
    let action: () -> Void
    @ViewBuilder let icon: Icon

    var body: some View {
        let line = MarkdownEditor.lineHeight
        let shape = RoundedRectangle(cornerRadius: line / 2, style: .continuous)
        HStack(alignment: .bottom, spacing: gutter) {
            MarkdownEditor(text: $text, focused: $focused, pasteImages: photos == nil || host == nil ? nil : paste)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholder).foregroundStyle(.tertiary).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .allowsHitTesting(!collapsed)
                // One line tall when collapsed, from the top: the rest is cut off, never drawn
                // outside the box while it shrinks or grows. Cut where the first line ends (the
                // editor's 8pt inset below it would show the top of the second)
                .frame(height: collapsed ? line - 8 : nil, alignment: .top)
                .clipped()
                .padding(.bottom, collapsed ? 8 : 0)
                .overlay(alignment: .trailing) {
                    if collapsed {
                        Image(systemName: "chevron.up").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 10)
                .overlay {
                    if collapsed {
                        // The whole box opens it: a tap, or a swipe up
                        Color.clear.contentShape(shape)
                            .onTapGesture(perform: expand)
                            .gesture(DragGesture(minimumDistance: 12).onEnded { g in
                                if g.translation.height < -20 { expand() }
                            })
                            .accessibilityElement()
                            .accessibilityLabel(text.isEmpty ? placeholder : text)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityHint("Opens the reply box")
                    }
                }
                .glassEffect(.regular.interactive(), in: shape)
            // Folded away, Send stays while there's something to send (picked answers, a
            // draft): one tap, not a tap to open the box and another to send
            if !collapsed || enabled {
                VStack(spacing: gutter) {
                    if !collapsed, let photos, !photos.wrappedValue.isEmpty {
                        PhotoStack(photos: photos)
                            .transition(.opacity.combined(with: .scale(0.5, anchor: .bottom)))
                    }
                    sendButton(line)
                }
                .transition(.opacity.combined(with: .scale(0.5)))
            }
        }
        .animation(motion, value: photos?.wrappedValue)
        .animation(motion, value: !collapsed || enabled)
    }

    private func sendButton(_ line: CGFloat) -> some View {
        // Sized by hand (not .glassProminent, which pads the label) so it's exactly one line tall
        Button(action: action) {
            icon
                .font(.body.weight(.semibold))
                .foregroundStyle(enabled ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .frame(width: line, height: line)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(enabled ? Glass.regular.tint(.accentColor).interactive() : Glass.regular, in: Circle())
        .disabled(!enabled)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel(label)
    }

    /// Pasted images join the stack at once and upload side by side, each a JPEG no wider than
    /// 2048 px (what Claude reads at full detail). Their paths go in the message on sending.
    private func paste(_ images: [UIImage]) {
        guard let photos, let host else { return }
        for image in images {
            let scale = min(1, 2048 / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let jpeg = renderer.jpegData(withCompressionQuality: 0.8) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            let photo = Photo(thumb: image.preparingThumbnail(of: CGSize(width: 160, height: 160 * image.size.height / max(image.size.width, 1))) ?? image)
            photos.wrappedValue.append(photo)
            Task {
                let path = try? await API(host: host).upload(jpeg)
                guard let i = photos.wrappedValue.firstIndex(where: { $0.id == photo.id }) else { return } // removed meanwhile
                photos.wrappedValue[i].path = path
                photos.wrappedValue[i].failed = path == nil
            }
        }
    }
}

/// A photo pasted into the reply box: uploading until it has a path on the machine.
struct Photo: Identifiable, Equatable {
    let id = UUID()
    let thumb: UIImage
    var path: String?
    var failed = false
}

extension [Photo] {
    /// Every photo is on the machine (none still uploading or failed)
    var uploaded: Bool { allSatisfy { $0.path != nil } }
    /// Their paths, a line each, for the message
    var paths: String { compactMap(\.path).joined(separator: "\n") }
}

/// The pasted photos, piled up above the send button with their count on the corner. A tap
/// opens a menu to take the last one or all of them out.
struct PhotoStack: View {
    @Binding var photos: [Photo]

    var body: some View {
        let side = MarkdownEditor.lineHeight
        Menu {
            Button("Remove last photo", systemImage: "minus.circle") { photos.removeLast() }
            if photos.count > 1 {
                Button("Remove all photos", systemImage: "trash", role: .destructive) { photos.removeAll() }
            }
        } label: {
            ZStack {
                // The newest on top; up to two more peek out behind it, turned a little
                ForEach(Array(photos.suffix(3).reversed().enumerated()), id: \.element.id) { depth, photo in
                    Image(uiImage: photo.thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.background, lineWidth: 1.5)
                        }
                        .overlay {
                            if depth == 0, photo.failed {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.white, .red)
                            } else if depth == 0, photo.path == nil {
                                ProgressView().tint(.white)
                            }
                        }
                        .rotationEffect(.degrees(Double(depth) * -7))
                        .offset(x: CGFloat(depth) * -3)
                        .zIndex(Double(-depth))
                        .transition(.opacity.combined(with: .scale(0.6)))
                }
            }
            .frame(width: side, height: side)
            .overlay(alignment: .topTrailing) {
                Text("\(photos.count)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(photos.contains(where: \.failed) ? Color.red : Color.accentColor, in: Capsule())
                    .offset(x: 6, y: -6)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(photos.count) photo\(photos.count == 1 ? "" : "s")" + (photos.contains(where: \.failed) ? ", one didn't upload" : ""))
    }
}

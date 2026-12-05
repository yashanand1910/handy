import PhotosUI
import SwiftUI

/// The gap between the chat's floating pieces: the current task, the reply box, its button.
let gutter: CGFloat = 8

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
    /// The machine a photo goes to; nil hides the photo button
    var host: Host? = nil
    let action: () -> Void
    @ViewBuilder let icon: Icon
    @State private var photo: PhotosPickerItem?
    @State private var uploading = false
    @State private var failed = false

    var body: some View {
        let line = MarkdownEditor.lineHeight
        let shape = RoundedRectangle(cornerRadius: line / 2, style: .continuous)
        HStack(alignment: .bottom, spacing: gutter) {
            if let host, !collapsed {
                PhotosPicker(selection: $photo, matching: .images) {
                    Group {
                        if uploading { ProgressView() } else { Image(systemName: failed ? "exclamationmark.triangle" : "photo") }
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: line, height: line)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .disabled(uploading)
                .accessibilityLabel(failed ? "Photo didn't upload; try again" : "Add a photo")
                .transition(.opacity.combined(with: .scale(0.5)))
                .onChange(of: photo) { _, item in
                    guard let item else { return }
                    photo = nil
                    Task { await attach(item, to: host) }
                }
            }
            MarkdownEditor(text: $text, focused: $focused)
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
            if !collapsed {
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
                .transition(.opacity.combined(with: .scale(0.5)))
            }
        }
    }

    /// Uploads the photo as a JPEG no wider than 2048 px (what Claude reads at full detail),
    /// then adds its path on a line of its own, so it's in the message Claude gets.
    private func attach(_ item: PhotosPickerItem, to host: Host) async {
        withAnimation(motion) { uploading = true; failed = false }
        defer { withAnimation(motion) { uploading = false } }
        do {
            guard let data = try await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else {
                throw APIError(errorDescription: "Couldn't read the photo")
            }
            let scale = min(1, 2048 / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            let path = try await API(host: host).upload(jpeg)
            text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + path + "\n"
        } catch {
            withAnimation(motion) { failed = true }
        }
    }
}

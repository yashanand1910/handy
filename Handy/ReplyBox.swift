import SwiftUI

/// The gap between the chat's floating pieces: the current task, the reply box, its button.
let gutter: CGFloat = 8

/// The one motion for everything in a chat (messages, scrolling, the input, the task strip,
/// the queue), so changes that happen together move together.
let motion = Animation.smooth(duration: 0.35)

/// The text box and its round button, as used by the chat and New session. One line of text
/// is exactly as tall as the button, so the two read as a pair.
struct ReplyBox<Icon: View>: View {
    @Binding var text: String
    @Binding var focused: Bool
    let placeholder: String
    let enabled: Bool
    let label: String
    let action: () -> Void
    @ViewBuilder let icon: Icon
    /// The text scrolls inside the box (so a swipe there scrolls, not collapses).
    var scrollable: Binding<Bool> = .constant(false)

    var body: some View {
        let line = MarkdownEditor.lineHeight
        HStack(alignment: .bottom, spacing: gutter) {
            MarkdownEditor(text: $text, focused: $focused, scrollable: scrollable)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholder).foregroundStyle(.tertiary).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, 10)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: line / 2, style: .continuous))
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
            .accessibilityLabel(label)
        }
    }
}

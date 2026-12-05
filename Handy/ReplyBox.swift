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
    let action: () -> Void
    @ViewBuilder let icon: Icon

    var body: some View {
        let line = MarkdownEditor.lineHeight
        let shape = RoundedRectangle(cornerRadius: line / 2, style: .continuous)
        HStack(alignment: .bottom, spacing: gutter) {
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
}

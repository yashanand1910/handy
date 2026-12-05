import SwiftUI

/// A card on Home until the Jump in Shortcut works.
struct JumpSetupCard: View {
    @Environment(Store.self) private var store

    var body: some View {
        Section {
            Button {
                store.jumpSetup = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "terminal").font(.title3).foregroundStyle(.tint)
                        .frame(width: 36, height: 36)
                        .glassEffect(.regular.tint(.accentColor.opacity(0.2)), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Set up Jump in").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text("Open any session straight in Rootshell").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
            }
            // A list button, not .plain: the whole row is the button, its padding too
            .swipeActions { Button("Done") { store.jumpReady = true }.tint(.green) }
        }
    }
}

/// The steps to make the "Handy" Shortcut, with what to copy and a test. Pushed from
/// Settings, or a sheet (in its own NavigationStack) from Home and Shortcuts.
struct JumpSetupView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    private let name = "Handy"

    var body: some View {
        List {
            Section {
                Text("Jump in opens a session's tmux pane in Rootshell, over `ssh <machine>`. iOS only lets Shortcuts do that, so it needs one Shortcut, made once.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("In Shortcuts") {
                Step(n: 1) {
                    HStack {
                        Text("New Shortcut named **\(name)**")
                        Spacer()
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = name }
                            .buttonStyle(.glass).controlSize(.small)
                    }
                }
                Step(n: 2) { Text("Add Rootshell's **Run Local Shell**") }
                Step(n: 3) { Text("Set its **Command** to **Shortcut Input**") }
                Button {
                    UIApplication.shared.open(URL(string: "shortcuts://create-shortcut")!)
                } label: {
                    Label("Open Shortcuts", systemImage: "square.2.layers.3d")
                }
            }
            Section {
                Button {
                    store.runJump("echo 'Jump in works'")
                } label: {
                    Label("Test it", systemImage: "play")
                }
                Button {
                    store.jumpReady = true
                    dismiss()
                } label: {
                    Label("It works", systemImage: "checkmark.circle")
                }
            } footer: {
                Text("Test runs the Shortcut with a harmless command. If it's missing, you'll come back here.")
            }
        }
        .navigationTitle("Jump in")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct Step<Content: View>: View {
    let n: Int
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)").font(.callout.weight(.bold)).foregroundStyle(.tint)
                .frame(width: 24, height: 24)
                .glassEffect(.regular, in: Circle())
            content.font(.callout)
        }
    }
}

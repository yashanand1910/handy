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
    private var testHost: Host? { store.hosts.first(where: \.online) }

    var body: some View {
        List {
            Section {
                Text("Jump in opens a session's tmux pane in Rootshell, through the profile named like its machine. iOS only lets Shortcuts do that, so it needs one Shortcut, made once.")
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
                Step(n: 2) { Text("Add **Get Dictionary from Input**, with **Shortcut Input**") }
                Step(n: 3) { Text("Add Rootshell's **Find Connection Profiles** where **Name is** the Dictionary's **profile**, limit 1") }
                Step(n: 4) { Text("Add **Open Connection Profile**: **Profile** is the found profile, **Command** is the Dictionary's **command**") }
                Button {
                    UIApplication.shared.open(URL(string: "shortcuts://create-shortcut")!)
                } label: {
                    Label("Open Shortcuts", systemImage: "square.2.layers.3d")
                }
            }
            Section {
                Button {
                    if let host = testHost { store.runJump("echo 'Jump in works'", on: host) }
                } label: {
                    Label("Test it", systemImage: "play")
                }
                .disabled(testHost == nil)
                Button {
                    store.jumpReady = true
                    dismiss()
                } label: {
                    Label("It works", systemImage: "checkmark.circle")
                }
            } footer: {
                Text("Test runs a harmless command on \(testHost?.name ?? "an online machine") through its profile. If the Shortcut is missing, you'll come back here.")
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

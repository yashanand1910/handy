import SwiftUI

/// A card on Home until each machine's Jump in Shortcut works.
struct JumpSetupCard: View {
    @Environment(Store.self) private var store
    let host: Host

    var body: some View {
        Section {
            Button {
                store.jumpSetup = host
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "terminal").font(.title3).foregroundStyle(.tint)
                        .frame(width: 36, height: 36)
                        .glassEffect(.regular.tint(.accentColor.opacity(0.2)), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Set up Jump in for \(host.name)").font(.subheadline.weight(.semibold))
                        Text("Open any session straight in Rootshell").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .swipeActions { Button("Done") { store.markJumpReady(host) }.tint(.green) }
        }
    }
}

/// The steps to make the "Handy <name>" Shortcut, with what to copy and a test.
struct JumpSetupView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let host: Host

    private var name: String { "Handy \(host.name)" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Jump in opens a session's tmux pane in Rootshell. iOS only lets Shortcuts do that, so it needs one Shortcut per machine, made once.")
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
                    Step(n: 2) { Text("Add Rootshell's **Open Connection Profile**, and pick your profile for **\(host.name)**") }
                    Step(n: 3) { Text("Set its **Command** to **Shortcut Input**") }
                    Button {
                        UIApplication.shared.open(URL(string: "shortcuts://create-shortcut")!)
                    } label: {
                        Label("Open Shortcuts", systemImage: "square.2.layers.3d")
                    }
                }
                Section {
                    Button {
                        store.runJump("echo 'Jump in works'", on: host)
                    } label: {
                        Label("Test it", systemImage: "play")
                    }
                    Button {
                        store.markJumpReady(host)
                        dismiss()
                    } label: {
                        Label("It works", systemImage: "checkmark.circle")
                    }
                } footer: {
                    Text("Test runs the Shortcut with a harmless command. If it's missing, you'll come back here.")
                }
            }
            .navigationTitle("Jump in on \(host.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "xmark") { dismiss() } }
        }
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

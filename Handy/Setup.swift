import SwiftUI

/// Home: one card per machine with something left to set up, opening its suggestions.
struct SetupCards: View {
    @Environment(Store.self) private var store
    @AppStorage("setupDismissed") private var dismissed = "" // machine:id pairs, space-separated
    @State private var open: Host?

    var body: some View {
        ForEach(store.hosts.filter { $0.online && !pending($0).isEmpty }) { host in
            let todo = pending(host)
            Section {
                Button { open = host } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "wrench.and.screwdriver").font(.title3).foregroundStyle(.tint)
                            .frame(width: 36, height: 36)
                            .glassEffect(.regular.tint(.accentColor.opacity(0.2)), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(todo.count == 1 ? todo[0].title : "Set up \(todo.count) things on \(host.name)")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text(todo.count == 1 ? host.name : todo.map(\.title).joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .swipeActions {
                    Button("Hide") {
                        withAnimation(motion) { dismissed += todo.map { " \(host.name):\($0.id)" }.joined() }
                    }
                }
            }
        }
        .sheet(item: $open) { host in
            NavigationStack {
                List { SetupSection(suggestions: store.setups[host.name]?.suggestions ?? []) }
                    .navigationTitle("Set up \(host.name)")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done", systemImage: "checkmark") { open = nil } }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func pending(_ host: Host) -> [MachineSetup.Suggestion] {
        let hidden = Set(dismissed.split(separator: " ").map(String.init))
        return (store.setups[host.name]?.suggestions ?? []).filter { !hidden.contains("\(host.name):\($0.id)") }
    }
}

/// A machine's suggestions: what each would turn on, and the command that does it.
struct SetupSection: View {
    let suggestions: [MachineSetup.Suggestion]

    var body: some View {
        Section("Set up") {
            ForEach(suggestions) { s in
                VStack(alignment: .leading, spacing: 6) {
                    Text(s.title).font(.subheadline.weight(.semibold))
                    Text(s.detail).font(.caption).foregroundStyle(.secondary)
                    if !s.fix.isEmpty {
                        HStack {
                            Text(s.fix).font(.caption.monospaced()).textSelection(.enabled)
                            Spacer()
                            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = s.fix }
                                .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.small)
                        }
                    }
                }
            }
        }
    }
}

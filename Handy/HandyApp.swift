import SwiftUI

@main
struct HandyApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var store = Store()
    @State private var whatsNew: [Release]?
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearance") private var appearance = "auto" // auto | light | dark, from Settings

    var body: some Scene {
        WindowGroup {
            Group {
                switch Demo.screen {
                case "activity":
                    ActivityDemo()
                case "widget":
                    UsageWidgetDemo()
                case "activityfull":
                    ActivityDemo(state: Demo.activityFull)
                case "solo":
                    ActivityDemo(state: Demo.activitySolo)
                case "needsyou":
                    ActivityDemo(state: Demo.activityNeedsYou)
                case "spawnactivity":
                    MachineActivityDemo()
                case "newmachine":
                    NewMachineView()
                case "machineinfo", "machineinstance":
                    MachineInfoView(host: Demo.host)
                case "settings":
                    SettingsView()
                case "chat", "busy", "background", "live", "slow", "first", "reply", "asks":
                    NavigationStack { ChatView(route: Route(host: Demo.host, id: "s1")) }
                default:
                    AgentsView()
                }
            }
            .environment(store)
            .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
            .onAppear { delegate.store = store }
            .onOpenURL { store.handle($0) }
            .sheet(item: Binding(get: { store.jumpSetup }, set: { store.jumpSetup = $0 })) { host in
                NavigationStack {
                    JumpSetupView(host: host)
                        .toolbar { Button("Done", systemImage: "xmark") { store.jumpSetup = nil } }
                }
                .environment(store)
            }
            .sheet(isPresented: Binding(get: { whatsNew != nil }, set: { if !$0 { closeWhatsNew() } })) {
                WhatsNewView(releases: whatsNew ?? [])
            }
            .onChange(of: store.releases, initial: true) { checkWhatsNew() }
            .task {
                guard Demo.screen == "theme" else { return }
                appearance = "dark"
                try? await Task.sleep(for: .seconds(2))
                appearance = "auto"
            }
        }
        // On an iPad keyboard (and in its menu bar): ⌘N and ⌘, from anywhere, even with the
        // sidebar hidden. ⌘↩ sends and ⌘. stops, in a chat.
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Session") { store.showNew = true }
                    .keyboardShortcut("n")
                    .disabled(!store.hosts.contains(where: \.online))
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { store.showSettings = true }
                    .keyboardShortcut(",")
            }
        }
        .onChange(of: scenePhase, initial: true) {
            if let screen = Demo.screen {
                store.loadDemo(screen)
                return
            }
            switch scenePhase {
            case .active:
                store.activate()
                Notifications.setUp()
                for host in store.hosts where host.online { Task { try? await API(host: host).seen() } }
            case .background:
                store.deactivate()
            default:
                break
            }
        }
    }

    /// The first launch of a new build shows its release notes (and any it skipped).
    private func checkWhatsNew() {
        let last = UserDefaults.standard.integer(forKey: "lastBuild")
        guard Demo.screen == nil, whatsNew == nil, last < Store.build else { return }
        let notes = store.releases.filter { $0.build <= Store.build && $0.build > (last == 0 ? Store.build - 1 : last) }
        if !notes.isEmpty { whatsNew = notes }
    }

    private func closeWhatsNew() {
        UserDefaults.standard.set(Store.build, forKey: "lastBuild")
        whatsNew = nil
    }
}

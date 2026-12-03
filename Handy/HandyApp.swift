import SwiftUI

@main
struct HandyApp: App {
    @State private var store = Store()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AgentsView()
                .environment(store)
        }
        .onChange(of: scenePhase, initial: true) {
            guard scenePhase == .active else { return }
            for host in store.hosts { Task { try? await API(host: host).seen() } }
        }
    }
}

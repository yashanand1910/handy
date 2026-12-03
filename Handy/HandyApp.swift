import SwiftUI

@main
struct HandyApp: App {
    @State private var store = Store()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                switch Demo.screen {
                case "chat", "busy":
                    NavigationStack { ChatView(host: Demo.host, agentID: "s1") }
                default:
                    AgentsView()
                }
            }
            .environment(store)
        }
        .onChange(of: scenePhase, initial: true) {
            if let screen = Demo.screen {
                store.loadDemo(busy: screen == "busy")
                return
            }
            switch scenePhase {
            case .active:
                store.activate()
                for host in store.hosts where host.online { Task { try? await API(host: host).seen() } }
            case .background:
                store.deactivate()
            default:
                break
            }
        }
    }
}

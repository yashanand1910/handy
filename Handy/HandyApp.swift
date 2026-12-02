import SwiftUI

@main
struct HandyApp: App {
    @State private var store = Store()

    var body: some Scene {
        WindowGroup {
            AgentsView()
                .environment(store)
        }
    }
}

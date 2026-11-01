import SwiftUI

@main
struct FarziPediaApp: App {
    @StateObject private var store = CodexStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(store)
                .tint(Theme.vermillion)
        }
    }
}

enum Route: Hashable {
    case render(String)
    case codex(String)
}

import SwiftUI

// MARK: - 室內測功儀手錶 App 入口（watchOS 10+）

@main
struct ErgWatchApp: App {
    @StateObject private var sessionManager = MainActor.assumeIsolated { ErgWatchSessionManager() }

    var body: some Scene {
        WindowGroup {
            ErgWatchView(manager: sessionManager)
        }
    }
}

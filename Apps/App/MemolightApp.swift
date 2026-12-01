import SwiftUI

@main
struct MemolightApp: App {
    var body: some Scene {
        WindowGroup {
            BackupView()
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1040, height: 720)
        .windowResizability(.contentMinSize)
        #endif
    }
}

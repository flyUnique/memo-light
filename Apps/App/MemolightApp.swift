import SwiftUI

@main
struct MemolightApp: App {
    var body: some Scene {
        WindowGroup {
            BackupView()
        }
        #if os(macOS)
        .defaultSize(width: 840, height: 700)
        #endif
    }
}

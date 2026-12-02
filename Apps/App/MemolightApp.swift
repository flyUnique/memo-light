import SwiftUI

@main
struct MemolightApp: App {
    var body: some Scene {
        WindowGroup("光影拾记") {
            BackupView()
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1040, height: 720)
        .windowResizability(.contentMinSize)
        .commands { WorkspaceCommands() }
        #endif
    }
}


#if os(macOS)
private struct WorkspaceDestinationKey: FocusedValueKey {
    typealias Value = Binding<WorkspaceSection>
}

extension FocusedValues {
    var workspaceDestination: Binding<WorkspaceSection>? {
        get { self[WorkspaceDestinationKey.self] }
        set { self[WorkspaceDestinationKey.self] = newValue }
    }
}

private struct WorkspaceCommands: Commands {
    @FocusedValue(\.workspaceDestination) private var destination

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { destination?.wrappedValue = .settings }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(destination == nil)
        }
        CommandGroup(replacing: .help) {
            Button(WorkspaceSection.guide.title) { destination?.wrappedValue = .guide }
                .keyboardShortcut("?", modifiers: .command)
                .disabled(destination == nil)
        }
    }
}
#endif

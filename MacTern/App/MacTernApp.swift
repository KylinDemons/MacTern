import SwiftUI

@main
enum MacTernEntryPoint {
    @MainActor static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        SSHForwardAddress.runHelperIfRequested(arguments)
        SSHDiagnosticAttempt.runHelperIfRequested(arguments)
        SSHPasswordPrompt.runHelperIfRequested(arguments)
        if arguments.first == LocalAdministratorProcessHelper.argument {
            LocalAdministratorProcessHelper.run(arguments.dropFirst())
        }
        MacTernApp.main()
    }
}

@MainActor
struct MacTernApp: App {
    @NSApplicationDelegateAdaptor(MacTernApplicationDelegate.self) private var applicationDelegate
    @State private var workspace: WorkspaceModel
    @State private var preferences: AppPreferences
    @State private var sidebarVisibility = NavigationSplitViewVisibility.automatic
    @State private var settingsWindow = SettingsWindowReference()
    @State private var aboutWindow = AboutWindowController()

    init() {
        let preferences = AppPreferences()
        _preferences = State(initialValue: preferences)
        _workspace = State(initialValue: WorkspaceModel(preferences: preferences))
    }

    var body: some Scene {
        Window("MacTern", id: "main") {
            WorkspaceView(workspace: workspace, preferences: preferences, sidebarVisibility: $sidebarVisibility,
                          onClose: mainWindowDidClose)
                .appAccentColor(preferences.accentColor)
                .frame(minWidth: 760, minHeight: 510)
                .onAppear {
                    applicationDelegate.workspace = workspace
                    preferences.applyAppearance()
                }
        }
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About MacTern") { aboutWindow.show() }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Connection…") { workspace.addConnection() }
                    .keyboardShortcut("n", modifiers: .command)
                Button("New Terminal") { workspace.openCurrentTerminal() }
                    .keyboardShortcut("t", modifiers: .command)
                Button("Toggle Split", action: workspace.toggleCurrentSplit)
                .keyboardShortcut("d", modifiers: .command)
                .disabled(workspace.host.kind == .serial || workspace.section == .terminalWorkbench)
            }
            CommandGroup(replacing: .sidebar) {
                Button("Toggle Sidebar", action: toggleSidebar)
                    .keyboardShortcut("s", modifiers: [.command, .control])
            }
        }

        Settings {
            SettingsView(preferences: preferences, workspace: workspace, windowReference: settingsWindow)
                .appAccentColor(preferences.accentColor)
        }
        .defaultSize(width: 620, height: 460)
        .windowResizability(.contentMinSize)
    }

    private func toggleSidebar() {
        sidebarVisibility = sidebarVisibility == .detailOnly ? .all : .detailOnly
    }

    private func mainWindowDidClose() {
        aboutWindow.close()
        settingsWindow.close()
        workspace.closeMainWindow()
    }
}

@MainActor
private final class MacTernApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: WorkspaceModel?

    func applicationWillTerminate(_ notification: Notification) {
        workspace?.shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let editors = RemoteTextEditorWindows.shared
        guard editors.needsQuitConfirmation else { return .terminateNow }
        Task {
            let shouldQuit = await editors.closeForQuit()
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }
}

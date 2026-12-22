import SwiftUI
import Sparkle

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
    @State private var needsInitialSetup: Bool
    @State private var sidebarVisibility = NavigationSplitViewVisibility.automatic
    @State private var settingsWindow = SettingsWindowReference()
    @State private var aboutWindow = AboutWindowController()
    private let initialSetup = InitialSetup()

    init() {
        let preferences = AppPreferences()
        _preferences = State(initialValue: preferences)
        _workspace = State(initialValue: WorkspaceModel(preferences: preferences))
        _needsInitialSetup = State(initialValue: !initialSetup.isComplete)
    }

    var body: some Scene {
        Window("MacTern", id: "main") {
            WorkspaceView(workspace: workspace, preferences: preferences, sidebarVisibility: $sidebarVisibility,
                          needsInitialSetup: needsInitialSetup, onHide: hideMainWindow, onClose: mainWindowDidClose)
                .sheet(isPresented: Binding(get: { needsInitialSetup }, set: { _ in })) {
                    InitialSetupView(store: workspace.store, complete: finishInitialSetup)
                }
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
                if let updater = applicationDelegate.updaterController?.updater {
                    CheckForUpdatesButton(updater: updater)
                } else {
                    Button("Check for Updates…") {
                        NSWorkspace.shared.open(URL(string: "https://github.com/KylinDemons/MacTern/releases/latest")!)
                    }
                }
            }
            CommandGroup(replacing: .appSettings) {
                SettingsLink { Label("Settings…", systemImage: "gearshape") }
                    .keyboardShortcut(",", modifiers: .command)
                    .disabled(needsInitialSetup)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Connection…") { workspace.addConnection() }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(needsInitialSetup)
                #if DEBUG && arch(arm64)
                if SPICEConsole.isInstalled {
                    Button("Open SPICE Console…", action: SPICEConsole.show)
                        .keyboardShortcut("o", modifiers: .command)
                }
                #endif
                Button("New Terminal") { workspace.openCurrentTerminal() }
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(needsInitialSetup)
                Button("Toggle Split", action: workspace.toggleCurrentSplit)
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(needsInitialSetup || workspace.host.kind == .serial || workspace.section == .terminalWorkbench)
            }
            CommandGroup(replacing: .sidebar) {
                Button("Toggle Sidebar", action: toggleSidebar)
                    .keyboardShortcut("s", modifiers: [.command, .control])
                    .disabled(needsInitialSetup)
            }
        }

        Settings {
            if !needsInitialSetup {
                SettingsView(preferences: preferences, workspace: workspace, windowReference: settingsWindow)
                    .appAccentColor(preferences.accentColor)
            }
        }
        .defaultSize(width: 620, height: 460)
        .windowResizability(.contentMinSize)
        .commandsRemoved()
    }

    private func finishInitialSetup() throws {
        try initialSetup.markComplete()
        needsInitialSetup = false
    }

    private func toggleSidebar() {
        sidebarVisibility = sidebarVisibility == .detailOnly ? .all : .detailOnly
    }

    private func mainWindowDidClose() {
        aboutWindow.close()
        settingsWindow.close()
        workspace.closeMainWindow()
    }

    private func hideMainWindow(_ window: NSWindow) {
        aboutWindow.close()
        settingsWindow.close()
        applicationDelegate.hiddenMainWindow = window
        window.orderOut(nil)
    }
}

@MainActor
private final class MacTernApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: WorkspaceModel?
    weak var hiddenMainWindow: NSWindow?

    let updaterController: SPUStandardUpdaterController? = {
        guard let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32 else { return nil }
        return SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let window = hiddenMainWindow else { return true }
        hiddenMainWindow = nil
        guard !window.isVisible else { return true }
        window.makeKeyAndOrderFront(nil)
        return false
    }

    #if DEBUG && arch(arm64)
    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(SPICEConsole.open)
    }
    #endif

    func applicationWillTerminate(_ notification: Notification) {
        SPICEConsole.closeAll()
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

private struct CheckForUpdatesButton: View {
    let updater: SPUUpdater
    @State private var canCheckForUpdates = false

    var body: some View {
        Button("Check for Updates…", action: updater.checkForUpdates)
            .disabled(!canCheckForUpdates)
            .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheckForUpdates = $0 }
    }
}

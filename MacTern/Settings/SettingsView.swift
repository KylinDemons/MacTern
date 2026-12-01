import AppKit
import SwiftUI

private let settingsSidebarMaximumWidth: CGFloat = 190

struct SettingsView: View {
    @Bindable var preferences: AppPreferences
    let workspace: WorkspaceModel

    @State private var pane: Pane = .general
    @State private var confirmsReopen = false
    @State private var reopening = false
    @State private var reopenError: String?
    @State private var confirmsKeychainDeletion = false
    @State private var securityError: String?
    @State private var keychainCleared = false

    private enum Pane: CaseIterable, Identifiable {
        case general, appearance, security

        var id: Self { self }

        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .appearance: String(localized: "Appearance")
            case .security: String(localized: "Security")
            }
        }

        var icon: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "circle.lefthalf.filled"
            case .security: "lock.shield"
            }
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $pane) {
                ForEach(Pane.allCases) { page in
                    Label(page.title, systemImage: page.icon)
                        .tag(page)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 140, ideal: 164, max: settingsSidebarMaximumWidth)
            .toolbar(removing: .sidebarToggle)
            .background { SettingsWindowConfiguration() }
        } detail: {
            Form {
                switch pane {
                case .general:
                    generalSettings
                case .appearance:
                    Section {
                        AppearancePicker(selection: $preferences.appearance)
                    }
                    TerminalThemeSettings(preferences: preferences)
                    TerminalFontSettings(preferences: preferences)
                    TerminalCursorSettings(preferences: preferences)
                case .security:
                    securitySettings
                }
            }
            .formStyle(.grouped)
            .navigationTitle(pane.title)
            .toolbarTitleDisplayMode(.inline)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 560, minHeight: 240)
        .onAppear(perform: preferences.applyAppearance)
        .alert("Reopen MacTern?", isPresented: $confirmsReopen) {
            Button("Cancel", role: .cancel) {}
            Button("Reopen", action: reopen)
        } message: {
            Text("Reopening MacTern applies the language change and closes active terminal sessions.")
        }
        .alert("Could Not Reopen MacTern", isPresented: Binding(
            get: { reopenError != nil },
            set: { if !$0 { reopenError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reopenError ?? "")
        }
        .alert("Delete MacTern’s Keychain Items?", isPresented: $confirmsKeychainDeletion) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Keychain Items", role: .destructive, action: clearKeychain)
        } message: {
            Text("This permanently deletes the credentials MacTern saved in the system Keychain, including SSH login passwords. Your saved connections and private key files are kept. You may need to enter passwords again.")
        }
        .alert("Security", isPresented: Binding(
            get: { securityError != nil },
            set: { if !$0 { securityError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(securityError ?? "")
        }
    }

    private var generalSettings: some View {
        Section {
            Picker("Language", selection: $preferences.language) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.title).tag(language)
                }
            }
            .pickerStyle(.menu)
            .disabled(reopening)

            if preferences.languageChangePending {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Reopen MacTern to apply the language change.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Reopen…", action: requestReopen)
                        .workspaceButtonStyle(prominent: true)
                        .disabled(reopening)
                }
            }
        }
    }

    @ViewBuilder private var securitySettings: some View {
        Section {
            Toggle("Verify Identity Before Connecting", isOn: Binding(
                get: { workspace.connectionSecurity.isRequired },
                set: { required in
                    Task {
                        do { try await workspace.setConnectionVerification(required) }
                        catch is CancellationError { return }
                        catch { securityError = error.localizedDescription }
                    }
                }
            ))
            .disabled(workspace.connectionSecurity.isAuthenticating || workspace.store.isClearingPasswords)
        } footer: {
            Text("Use Touch ID, Apple Watch, or your Mac login password before opening a new SSH or Telnet connection.")
        }

        Section("Keychain") {
            Button(role: .destructive) {
                keychainCleared = false
                confirmsKeychainDeletion = true
            } label: {
                Text("Delete MacTern’s Keychain Items…")
                    .foregroundStyle(.red)
            }
            .disabled(workspace.store.isClearingPasswords || workspace.connectionSecurity.isAuthenticating)
            if workspace.store.isClearingPasswords {
                ProgressView("Deleting Keychain items…").controlSize(.small)
            } else if keychainCleared {
                Text("MacTern’s Keychain items were deleted.").foregroundStyle(.secondary)
            }
        }
    }

    private func clearKeychain() {
        Task {
            do {
                try await workspace.clearSavedSSHPasswords()
                keychainCleared = true
            } catch {
                securityError = error.localizedDescription
            }
        }
    }

    private func requestReopen() {
        if workspace.sessions.contains(where: { $0.state.isOpen }) {
            confirmsReopen = true
        } else {
            reopen()
        }
    }

    private func reopen() {
        reopening = true
        Task {
            do {
                try await preferences.reopenApplication()
            } catch {
                reopenError = error.localizedDescription
                reopening = false
            }
        }
    }
}

private struct SettingsWindowConfiguration: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        SidebarHost()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class SidebarHost: NSView {
        private weak var observedSidebar: NSSplitViewItem?
        private var collapseObservation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else {
                collapseObservation = nil
                observedSidebar = nil
                return
            }

            // The Settings scene applies AppKit's preference toolbar style during window setup.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.toolbarStyle = .unified
                self.configureSidebar()
            }
        }

        override func layout() {
            super.layout()
            DispatchQueue.main.async { [weak self] in self?.configureSidebar() }
        }

        private func configureSidebar() {
            let splitView = sequence(first: self as NSView, next: { $0.superview })
                .first { $0 is NSSplitView } as? NSSplitView
            guard let controller = splitView?.delegate as? NSSplitViewController,
                  let sidebar = controller.splitViewItems.first else { return }

            // AppKit uses this limit when the divider is dragged.
            if sidebar.maximumThickness != settingsSidebarMaximumWidth {
                sidebar.maximumThickness = settingsSidebarMaximumWidth
            }

            if observedSidebar !== sidebar {
                observedSidebar = sidebar
                // SwiftUI reapplies the sidebar's default collapse behavior on view updates.
                collapseObservation = sidebar.observe(\.canCollapse, options: [.new]) { [weak self] _, change in
                    guard change.newValue == true else { return }
                    DispatchQueue.main.async { [weak self] in self?.configureSidebar() }
                }
            }

            guard sidebar.canCollapse || sidebar.canCollapseFromWindowResize else { return }
            sidebar.canCollapse = false
            sidebar.canCollapseFromWindowResize = false
        }
    }
}

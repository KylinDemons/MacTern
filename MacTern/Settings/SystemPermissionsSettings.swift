import AppKit
import SwiftUI

private let permissionIconWidth: CGFloat = 20

struct SystemPermissionsSettings: View {
    var body: some View {
        Section {
            LocalNetworkPermissionControls()
                .padding(.vertical, 6)
        } footer: {
            LocalNetworkPermissionControls.settingsFootnote
        }

        Section {
            FullDiskAccessPermissionControls()
                .padding(.vertical, 6)
        } footer: {
            Text("In System Settings → Privacy & Security → Full Disk Access, enable MacTern. If it isn’t listed, click + to add it. Reopen MacTern if macOS asks.")
        }
    }
}

private struct FullDiskAccessPermissionControls: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "internaldrive")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: permissionIconWidth)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Full Disk Access").font(.headline)
                Text("Some local terminal commands need this permission to access files protected by macOS.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Request Full Disk Access", action: openSystemSettings)
                    .buttonStyle(.bordered)
                    .padding(.top, 3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func openSystemSettings() {
        let privacySettings = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        if let fullDiskAccessURL = URL(string: privacySettings + "?Privacy_AllFiles"),
           NSWorkspace.shared.open(fullDiskAccessURL) {
            return
        }
        if let privacySettingsURL = URL(string: privacySettings) {
            NSWorkspace.shared.open(privacySettingsURL)
        }
    }
}

struct LocalNetworkPermissionControls: View {
    @State private var status: LocalNetworkPermission.Status?
    @State private var checkID: UUID?
    @State private var isChecking = false
    @State private var refreshOnReturn = false

    @ViewBuilder static var settingsFootnote: some View {
        if LocalNetworkPermission.isRequired {
            Text("Manage this permission in System Settings → Privacy & Security → Local Network.")
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "network")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: permissionIconWidth)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Local Network").font(.headline)
                    Spacer()
                    statusLabel.font(.callout)
                }
                Text("Connect to local devices over SSH or Telnet, transfer files, and discover devices on your network.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if LocalNetworkPermission.isRequired {
                    if let statusHint {
                        Text(statusHint)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Button(action: check) {
                            // Keep the focus ring aligned when the button title changes.
                            ZStack {
                                Text("Check and Request Access").opacity(status == nil ? 1 : 0)
                                Text("Check Again").opacity(status == nil ? 0 : 1)
                            }
                        }
                        .accessibilityLabel(status == nil ? Text("Check and Request Access") : Text("Check Again"))
                        .disabled(isChecking)
                        Button("Open System Settings") {
                            refreshOnReturn = checkID != nil
                            LocalNetworkPermission.openSystemSettings()
                        }
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 3)
                }
            }
        }
        .task(id: checkID) {
            guard checkID != nil else { return }
            let result = await LocalNetworkPermission.check()
            guard !Task.isCancelled else { return }
            status = result
            isChecking = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard refreshOnReturn else { return }
            refreshOnReturn = false
            check()
        }
    }

    @ViewBuilder private var statusLabel: some View {
        if !LocalNetworkPermission.isRequired {
            Text("Not Required").foregroundStyle(.secondary)
        } else if isChecking {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Checking…").foregroundStyle(.secondary)
            }
        } else {
            switch status {
            case .allowed:
                Label("Access Available", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .blocked:
                Label("Access Blocked", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
            case .unavailable:
                Text("Could Not Verify").foregroundStyle(.secondary)
            case nil:
                Text("Not Checked").foregroundStyle(.secondary)
            }
        }
    }

    private var statusHint: String? {
        guard !isChecking else { return nil }
        switch status {
        case .blocked:
            return String(localized: "Click Allow if macOS shows a prompt, or turn on access for MacTern in System Settings.")
        case .unavailable:
            return String(localized: "Connect to Wi-Fi or Ethernet and check again.")
        default:
            return nil
        }
    }

    private func check() {
        isChecking = true
        checkID = UUID()
    }
}

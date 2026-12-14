import AppKit
import SwiftUI

struct SystemPermissionsSettings: View {
    var body: some View {
        Section {
            LocalNetworkPermissionControls()
                .padding(.vertical, 6)
        } footer: {
            LocalNetworkPermissionControls.settingsFootnote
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
                        Button(status == nil ? String(localized: "Check and Request Access")
                               : String(localized: "Check Again"), action: check)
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

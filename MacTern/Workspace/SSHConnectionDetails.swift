import AppKit
import Observation
import SwiftUI

enum SSHConnectionStatus {
    case idle, running, succeeded, failed, cancelled
}

enum SSHHostTrustDecision {
    case cancel, once, save
}

@MainActor
protocol SSHConnectionProgress: Observable {
    var endpoint: String { get }
    var status: SSHConnectionStatus { get }
    var phaseTitles: [String] { get }
    var phaseIndex: Int { get }
    var issue: String? { get }
    var localNetworkBlocked: Bool { get }
    var logs: [String] { get }
    var logRevision: Int { get }
    var challenge: SSHHostKeyChallenge? { get }
    var credential: SSHCredentialRequest? { get }

    func cancel()
    func chooseTrust(_ value: SSHHostTrustDecision)
    func respondToCredential(with value: String?)
}

struct SSHConnectionDetails: View {
    let connection: any SSHConnectionProgress
    var dismissOnSuccess = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccentColor) private var accentColor
    @State private var response = ""
    @State private var invalidResponse = false
    @FocusState private var responseFocused: Bool

    var body: some View {
        Group {
            if let challenge = connection.challenge {
                hostFingerprint(challenge)
            } else {
                diagnostics
            }
        }
        .padding(23)
        .frame(width: 680)
        .interactiveDismissDisabled(connection.status == .running)
        .task(id: connection.status) {
            if dismissOnSuccess, connection.status == .succeeded { dismiss() }
        }
        .onDisappear {
            if connection.status == .running { connection.cancel() }
        }
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 16) {
            sheetHeading(String(localized: "SSH Connection Details"), icon: "network", color: accentColor)
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    let phaseTitles = connection.phaseTitles
                    ForEach(phaseTitles.indices, id: \.self) { phase in
                        let indicator = phaseIndicator(phase)
                        Label(phaseTitles[phase], systemImage: indicator.icon)
                            .foregroundStyle(indicator.color)
                            .accessibilityValue(indicator.label)
                    }
                }
                .font(.callout)
                .frame(width: 148, alignment: .leading)
                .padding(.top, 6)
                logView
            }

            if let request = connection.credential {
                credentialForm(request)
            } else if let issue = connection.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .lineLimit(3)
                    .help(issue)
            }

            Divider()
            HStack {
                Button("Copy Log", systemImage: "document.on.document") {
                    copy(connection.logs.joined(separator: "\n"))
                }
                if connection.localNetworkBlocked {
                    Button("Open System Settings", action: LocalNetworkPermission.openSystemSettings)
                }
                Spacer()
                if connection.status == .running {
                    Button("Cancel Connection", role: .cancel, action: connection.cancel)
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Close") { dismiss() }
                        .appAccentTint()
                        .keyboardShortcut(.defaultAction)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: connection.logs.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("log-end")
                }
                .padding(11)
            }
            .frame(height: 304)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary)
                    .allowsHitTesting(false)
            }
            .onChange(of: connection.logRevision, initial: true) { _, _ in
                if connection.status == .running { proxy.scrollTo("log-end", anchor: .bottom) }
            }
            .accessibilityLabel("OpenSSH Log")
        }
    }

    private func credentialForm(_ request: SSHCredentialRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: request.prompt)
                .font(.callout)
                .lineLimit(4)
                .help(request.prompt)
            HStack {
                Group {
                    if request.visible {
                        TextField("SSH Response", text: $response)
                    } else {
                        SecureField("SSH Response", text: $response)
                    }
                }
                .focused($responseFocused)
                .onSubmit(submitCredential)
                Button("Continue", action: submitCredential)
                    .buttonStyle(.borderedProminent)
                    .appAccentTint()
            }
            if invalidResponse {
                Text("The SSH response must be under 1,023 UTF-8 bytes with no line breaks or null characters.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: request.id, initial: true) { _, _ in
            response = ""
            invalidResponse = false
            responseFocused = true
        }
    }

    private func hostFingerprint(_ challenge: SSHHostKeyChallenge) -> some View {
        let warningColor = challenge.changed ? Color.red : accentColor
        return VStack(alignment: .leading, spacing: 16) {
            sheetHeading(challenge.changed ? String(localized: "Host Fingerprint Changed (High Risk)")
                         : String(localized: "Verify Host Fingerprint"),
                         icon: challenge.changed ? "exclamationmark.triangle.fill" : "lock.shield",
                         color: warningColor, titleColor: challenge.changed ? .red : .primary,
                         subtitle: challenge.current.destination)

            Text(challenge.changed
                 ? String(localized: "The server presented a different SSH host key. A changed key can indicate interception. Verify the new SHA256 fingerprint with your server administrator before continuing.")
                 : String(localized: "This host key has not been saved. Verify the SHA256 fingerprint with your server administrator before continuing."))
                .font(.callout)
                .foregroundStyle(challenge.changed ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(warningColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))

            fingerprint(challenge.current, title: String(localized: "Current Fingerprint"))
            if challenge.changed {
                if let previous = challenge.previous {
                    fingerprint(previous, title: String(localized: "Saved Fingerprint"))
                } else {
                    Label("The previous fingerprint could not be read.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
            }

            Divider()
            HStack {
                Button("Continue Once") { connection.chooseTrust(.once) }
                Spacer()
                Button("Cancel Connection", role: .cancel) { connection.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(challenge.changed ? String(localized: "Accept and Update") : String(localized: "Trust and Save")) {
                    connection.chooseTrust(.save)
                }
                .buttonStyle(.borderedProminent)
                .tint(warningColor)
            }
        }
    }

    private func fingerprint(_ key: SSHHostKey, title: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("Copy SHA256") { copy(key.sha256) }
                Button("Copy MD5") { copy(key.md5) }
            }
            Text(verbatim: key.sha256)
            Text(verbatim: key.md5)
        }
        .font(.system(.callout, design: .monospaced))
        .textSelection(.enabled)
    }

    private func sheetHeading(_ title: String, icon: String, color: Color, titleColor: Color = .primary,
                              subtitle: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.weight(.semibold))
                    .foregroundStyle(titleColor)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle ?? connection.endpoint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func phaseIndicator(_ phase: Int) -> (icon: String, color: Color, label: String) {
        if connection.status == .succeeded || phase < connection.phaseIndex {
            return ("checkmark.circle.fill", .green, String(localized: "Completed"))
        }
        if phase == connection.phaseIndex {
            switch connection.status {
            case .running: return ("circle.dotted", accentColor, String(localized: "In Progress"))
            case .failed: return ("xmark.circle.fill", .red, String(localized: "Failed"))
            case .cancelled: return ("minus.circle", .secondary, String(localized: "Cancelled"))
            default: break
            }
        }
        return ("circle", .secondary, String(localized: "Pending"))
    }

    private func submitCredential() {
        guard response.isEmpty || SSHPasswordKeychain.isValid(response) else {
            invalidResponse = true
            return
        }
        connection.respondToCredential(with: response)
        response = ""
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

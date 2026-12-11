import Foundation
import Observation

@MainActor @Observable
final class SSHWorkspaceConnection: SSHConnectionProgress {
    private enum Phase: Int, CaseIterable {
        case configuration, network, handshake, authentication

        var title: String {
            switch self {
            case .configuration: String(localized: "Prepare connection")
            case .network: String(localized: "Connect to server")
            case .handshake: String(localized: "SSH handshake")
            case .authentication: String(localized: "Authenticate")
            }
        }
    }

    private struct Snapshot: Codable {
        let identity: String
        let details: HostDetails
        let collectedAt: Date?
    }

    private(set) var host: HostProfile
    private(set) var status = SSHConnectionStatus.idle
    private var phase = Phase.configuration
    private(set) var details: HostDetails?
    private(set) var capabilities: SSHHostCapabilities?
    private(set) var detailsIssue: String?
    private(set) var collectedAt: Date?
    private(set) var uptime: TimeInterval?
    private(set) var swapUsed: UInt64?
    private(set) var isConnected = false
    private(set) var isDisconnecting = false
    private(set) var hasRefreshedDetails = false
    private let defaults: UserDefaults
    private let preferences: AppPreferences
    @ObservationIgnored private var healthCheck: Task<Void, Never>?
    private var backgroundDetails: Task<Void, Never>?
    @ObservationIgnored private var pausesAutomaticDetails = false
    @ObservationIgnored private var display: X11Display?
    private(set) var issue: String?
    private(set) var localNetworkBlocked = false
    private(set) var logs: [String] = []
    private(set) var logRevision = 0
    private(set) var challenge: SSHHostKeyChallenge?
    private(set) var credential: SSHCredentialRequest?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var decision: CheckedContinuation<SSHHostTrustDecision, Never>?

    var endpoint: String { host.endpoint }
    var isRefreshingDetails: Bool { backgroundDetails != nil }
    var phaseTitles: [String] { Phase.allCases.map(\.title) }
    var phaseIndex: Int { phase.rawValue }

    init(host: HostProfile, preferences: AppPreferences, defaults: UserDefaults = .standard) {
        self.host = host
        self.preferences = preferences
        self.defaults = defaults
        if let bytes = defaults.data(forKey: Self.detailsPreference(for: host.id)),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: bytes),
           snapshot.identity == OpenSSH.profileIdentity(host) {
            details = snapshot.details
            collectedAt = snapshot.collectedAt
        }
    }

    func connect(using workspace: WorkspaceModel, onConnected: (() -> Void)? = nil) {
        guard status != .running, !isDisconnecting else { return }
        status = .running
        phase = .configuration
        issue = nil
        localNetworkBlocked = false
        logs.removeAll()
        logRevision = 0
        append(String(localized: "Preparing SSH connection to \(endpoint)…"))
        task = Task {
            do {
                try Task.checkCancellation()
                let alreadyConnected = await workspace.ssh.isConnected(to: host)
                try Task.checkCancellation()
                if alreadyConnected {
                    isConnected = true
                    append(String(localized: "Reusing the SSH connection."))
                } else {
                    if isConnected {
                        connectionLost(using: workspace, reconnecting: true)
                    } else {
                        resetConnection()
                    }
                    try workspace.checkSSHCredentialStorage()
                    let x11Configuration = try await prepareDisplay()
                    try await establish(using: workspace.ssh, trust: workspace.sshHostTrust, x11Display: x11Configuration)
                    isConnected = true
                }
                watchConnection(using: workspace)
                try Task.checkCancellation()
                status = .succeeded
                onConnected?()
                if pausesAutomaticDetails {
                    reportDetailsIssue(String(localized: "An SSH connection dropped during host inspection. Use Refresh to try again."))
                    capabilities = SSHHostCapabilities(platform: details?.remotePlatform ?? .unknown, hasSFTP: false,
                                                       features: [], containerEngines: [], reachableContainerEngines: [])
                } else {
                    refreshDetailsInBackground(using: workspace.ssh)
                }
            } catch {
                if !isConnected { resetConnection() }
                if Task.isCancelled || error is CancellationError {
                    status = issue == nil ? .cancelled : .failed
                    if issue == nil { append(String(localized: "Connection cancelled.")) }
                } else {
                    status = .failed
                    issue = error.localizedDescription
                    append(error.localizedDescription)
                }
            }
            respondToCredential(with: nil)
            chooseTrust(.cancel)
            task = nil
        }
    }

    func cancel() {
        task?.cancel()
        respondToCredential(with: nil)
        chooseTrust(.cancel)
    }

    func disconnect(using workspace: WorkspaceModel) {
        guard isConnected, !isDisconnecting else { return }
        isDisconnecting = true
        cancel()
        Task { [host] in
            defer { isDisconnecting = false }
            await waitForCurrentAttempt()
            guard await workspace.ssh.disconnectAndWait(host) else {
                workspace.problem = String(localized: "Could not disconnect from “\(host.name)”.")
                return
            }
            resetConnection()
            issue = nil
            status = .idle
            workspace.sshConnectionDidDisconnect(self)
        }
    }

    func waitForCurrentAttempt() async {
        await task?.value
    }

    func chooseTrust(_ value: SSHHostTrustDecision) {
        challenge = nil
        let continuation = decision
        decision = nil
        continuation?.resume(returning: value)
    }

    func respondToCredential(with value: String?) {
        let request = credential
        credential = nil
        request?.complete(with: value.map { Data($0.utf8) })
    }

    static func detailsPreference(for id: UUID) -> String { "sshHostDetails.v1.\(id.uuidString)" }

    func clearLiveDetails() {
        uptime = nil
        swapUsed = nil
    }

    func updateProfile(_ profile: HostProfile) {
        if host != profile { host = profile }
    }

    func resetConnection() {
        healthCheck?.cancel()
        healthCheck = nil
        cancelBackgroundDetails()
        isConnected = false
        capabilities = nil
        detailsIssue = nil
        hasRefreshedDetails = false
        clearLiveDetails()
        display?.stop()
        display = nil
    }

    func refreshDetailsInBackground(using ssh: OpenSSH) {
        guard isConnected, !isDisconnecting else { return }
        cancelBackgroundDetails()
        detailsIssue = nil
        append(String(localized: "Reading host details…"))
        backgroundDetails = Task { [weak self] in
            guard let self else { return }
            try? await readHost(using: ssh)
            guard !Task.isCancelled else { return }
            let connected = await ssh.isConnected(to: host)
            guard !Task.isCancelled else { return }
            pausesAutomaticDetails = !connected
            backgroundDetails = nil
        }
    }

    private func readHost(using ssh: OpenSSH) async throws {
        let target = host
        let endpoints = ContainerWorkspaceModel.savedEndpoints(for: target.id)
        var platform = SSHPlatform.unknown
        do {
            let kernel = try await SSHPlatform.detectKernel(from: target, ssh: ssh)
            platform = SSHPlatform(kernel: kernel)
            let result = try await SSHPlatform.readDetails(from: target, ssh: ssh, kernel: kernel)
            try Task.checkCancellation()
            guard isConnected else { return }
            save(result)
            uptime = result.uptime
            swapUsed = result.swapUsed
            platform = result.remotePlatform
        } catch {
            try Task.checkCancellation()
            guard isConnected else { return }
            // A forced command or an SFTP-only account may permit login without a system probe.
            reportDetailsIssue(error.localizedDescription)
        }
        let hasSFTP = (try? await SFTPClient(host: target, ssh: ssh).checkAvailability()) != nil
        try Task.checkCancellation()
        let detected = try await SSHHostCapabilities.read(from: target, ssh: ssh, platform: platform,
                                                        hasSFTP: hasSFTP, containerEndpoints: endpoints)
        try Task.checkCancellation()
        if isConnected { capabilities = detected }
    }

    private func reportDetailsIssue(_ message: String) {
        detailsIssue = message
        hasRefreshedDetails = false
        append(message)
    }

    private func cancelBackgroundDetails() {
        backgroundDetails?.cancel()
        backgroundDetails = nil
    }

    private func watchConnection(using workspace: WorkspaceModel) {
        guard healthCheck == nil else { return }
        let ssh = workspace.ssh
        healthCheck = Task { [weak self, weak workspace, host] in
            while (try? await Task.sleep(for: .seconds(2))) != nil {
                let connected = await ssh.isConnected(to: host)
                guard !Task.isCancelled, let self, let workspace else { return }
                if !connected, !isDisconnecting {
                    connectionLost(using: workspace, reconnecting: false)
                    return
                }
            }
        }
    }

    private func connectionLost(using workspace: WorkspaceModel, reconnecting: Bool) {
        guard isConnected else { return }
        if isRefreshingDetails { pausesAutomaticDetails = true }
        resetConnection()
        if !reconnecting {
            let message = String(localized: "“\(host.name)” disconnected.")
            issue = message
            append(message)
            if status == .running { cancel() } else { status = .failed }
        }
        workspace.sshConnectionDidDrop(self, reconnecting: reconnecting)
    }

    private func prepareDisplay() async throws -> X11DisplayConfiguration? {
        guard host.sshX11Mode != nil else { return nil }
        let display = try X11Display(hostName: host.name, preferences: preferences)
        self.display = display
        display.onFailure = { [weak self] message in self?.append(message) }
        return try await display.start()
    }

    private func save(_ result: HostDetails) {
        let timestamp = Date.now
        details = result
        collectedAt = timestamp
        hasRefreshedDetails = isConnected
        let snapshot = Snapshot(identity: OpenSSH.profileIdentity(host), details: result, collectedAt: timestamp)
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.detailsPreference(for: host.id))
        }
    }

    private func establish(using ssh: OpenSSH, trust: SSHHostTrustStore, x11Display: X11DisplayConfiguration?) async throws {
        let hopProfiles = host.jumpChain.map { hop in
            if case .profile(let id) = hop { return id }
            return host.id
        }
        let profiles = hopProfiles + [host.id]
        let policies = profiles.map { trust.policy(for: $0) }
        var approvals: [Int: (key: SSHHostKey, save: Bool)] = [:]

        retry: while true {
            try Task.checkCancellation()
            let (events, continuation) = AsyncStream<SSHDiagnosticEvent>.makeStream()
            func check(at index: Int) -> SSHDiagnosticAttempt {
                SSHDiagnosticAttempt(trustPolicy: policies[index], approved: approvals[index]?.key, events: continuation)
            }
            let hopAttempts = hopProfiles.indices.map { check(at: $0) }
            let attempt = check(at: hopProfiles.count)
            let attempts = hopAttempts + [attempt]
            let reader = Task {
                for await event in events {
                    switch event {
                    case .log(let line): record(line)
                    case .credential(let request):
                        guard task?.isCancelled == false else {
                            request.complete(with: nil)
                            continue
                        }
                        if let credential { credential.complete(with: nil) }
                        advance(to: .authentication)
                        credential = request
                    }
                }
            }
            let output: CommandOutput
            do {
                output = try await ssh.connect(host, attempt: attempt, hopAttempts: hopAttempts, x11Display: x11Display) {
                    continuation.yield(.log($0))
                }
            } catch {
                continuation.finish()
                await reader.value
                throw error
            }
            continuation.finish()
            await reader.value
            respondToCredential(with: nil)
            try Task.checkCancellation()
            for (index, check) in attempts.enumerated() {
                guard let challenge = check.challenge(from: output) else { continue }
                let choice = await withCheckedContinuation { continuation in
                    self.decision = continuation
                    self.challenge = challenge
                }
                guard choice != .cancel else { throw CancellationError() }
                approvals[index] = (challenge.current, choice == .save)
                phase = .network
                append(String(localized: "Retrying with the confirmed host fingerprint."))
                continue retry
            }
            if output.status != 0 {
                let log = String(decoding: output.stderr, as: UTF8.self)
                if #available(macOS 15, *), phase == .network,
                   await SSHDiagnosticAttempt.localNetworkBlocked(in: log) {
                    try Task.checkCancellation()
                    localNetworkBlocked = true
                    throw MacTernError(message: String(localized: "Allow MacTern to access the local network in System Settings."))
                }
                try Task.checkCancellation()
                let tail = log.split(whereSeparator: \.isNewline).last { !$0.hasPrefix("debug") }
                throw MacTernError(message: tail.map { Self.displayLine(String($0)) }
                                   ?? String(localized: "SSH exited with status \(output.status)."))
            }
            let verified = profiles.indices.filter {
                approvals[$0]?.save == true && attempts[$0].verifiedApprovedKey()
            }
            for (profileID, indices) in Dictionary(grouping: verified, by: { profiles[$0] }) {
                guard let first = indices.first else { continue }
                let keys = indices.compactMap { approvals[$0]?.key }
                try trust.remember(keys, for: profileID, ifUnchanged: policies[first])
            }
            return
        }
    }

    private func record(_ line: String) {
        if line.contains("Connecting to ") || line.contains("Executing proxy command:") {
            advance(to: .network)
        } else if line.contains("Connection established.") || line.contains("Remote protocol version") {
            advance(to: .handshake)
        } else if line.contains("Authentications that can continue:") || line.contains("Authenticated to ") {
            advance(to: .authentication)
        }
        append(line)
    }

    private func advance(to next: Phase) {
        if next.rawValue > phase.rawValue { phase = next }
    }

    private func append(_ line: String) {
        logs.append(Self.displayLine(line))
        if logs.count > 1400 { logs.removeFirst(logs.count - 1200) }
        logRevision += 1
    }

    private static func displayLine(_ line: String) -> String {
        let scalars = line.unicodeScalars.filter {
            $0.value == 9 || !CharacterSet.controlCharacters.contains($0)
        }
        return String(String.UnicodeScalarView(scalars.prefix(4096)))
    }
}

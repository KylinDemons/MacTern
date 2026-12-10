import Foundation
import Observation

@MainActor @Observable
final class ContainerWorkspaceModel {
    struct OperationResult: Identifiable {
        let id = UUID()
        let title: String
        let output: String
        let failed: Bool
    }

    let host: HostProfile
    let platform: SSHPlatform
    @ObservationIgnored private let ssh: OpenSSH
    @ObservationIgnored private let defaults: UserDefaults
    private var endpoints: [String: String]
    private var reachableEngines: Set<ContainerEngine>
    private(set) var preferredEngine: ContainerEngine?
    private(set) var installedEngines: [ContainerEngine]?
    private(set) var version: String?
    private(set) var containers: [ManagedContainer]?
    private(set) var images: [ManagedImage]?
    private(set) var metrics: [String: ContainerMetrics] = [:]
    private(set) var reclaimableBytes: Int64?
    private(set) var connectionIssue: String?
    private(set) var containerIssue: String?
    private(set) var imageIssue: String?
    private(set) var isRefreshing = false
    private(set) var refreshID = UUID()
    private(set) var operation: String?
    var operationResult: OperationResult?
    @ObservationIgnored private var refreshGeneration = UUID()

    init(host: HostProfile, ssh: OpenSSH, platform: SSHPlatform, reachableEngines: Set<ContainerEngine>,
         defaults: UserDefaults = .standard) {
        self.host = host
        self.ssh = ssh
        self.platform = platform
        self.reachableEngines = reachableEngines
        self.defaults = defaults
        let key = Self.settingsKey(for: host.id)
        preferredEngine = defaults.string(forKey: key + ".engine").flatMap(ContainerEngine.init(rawValue:))
        endpoints = Self.savedEndpoints(for: host.id, defaults: defaults)
    }

    private static func settingsKey(for id: HostProfile.ID) -> String {
        "containerWorkspace.v1.\(id.uuidString)"
    }

    static func savedEndpoints(for id: HostProfile.ID, defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: settingsKey(for: id) + ".endpoints") as? [String: String] ?? [:]
    }

    static func removeSettings(for id: HostProfile.ID, defaults: UserDefaults = .standard) {
        let key = settingsKey(for: id)
        defaults.removeObject(forKey: key + ".engine")
        defaults.removeObject(forKey: key + ".endpoints")
    }

    var engine: ContainerEngine {
        preferredEngine ?? ContainerEngine.allCases.first(where: reachableEngines.contains) ?? installedEngines?.first ?? .docker
    }
    var target: ContainerTarget { ContainerTarget(engine: engine, endpoint: endpoints[engine.rawValue] ?? "", platform: platform) }
    var canManageNetworks: Bool {
        operation == nil && !isRefreshing && connectionIssue == nil && installedEngines?.contains(engine) == true
    }
    var canOperate: Bool {
        canManageNetworks && (containers != nil || images != nil)
    }

    func selectEngine(_ engine: ContainerEngine?) {
        guard preferredEngine != engine, operation == nil else { return }
        let oldTarget = target
        preferredEngine = engine
        defaults.set(engine?.rawValue, forKey: Self.settingsKey(for: host.id) + ".engine")
        if target != oldTarget { clearInventory() }
        requestRefresh()
    }

    func setEndpoint(_ value: String, for engine: ContainerEngine) {
        guard operation == nil else { return }
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = value.hasPrefix("/") ? "unix://" + value : value
        guard endpoint != endpoints[engine.rawValue, default: ""] else { return }
        endpoints[engine.rawValue] = endpoint.isEmpty ? nil : endpoint
        defaults.set(endpoints, forKey: Self.settingsKey(for: host.id) + ".endpoints")
        clearInventory()
        requestRefresh()
    }

    func requestRefresh() { refreshID = UUID() }

    func updateReachableEngines(_ engines: Set<ContainerEngine>) {
        guard reachableEngines != engines else { return }
        let oldTarget = target
        reachableEngines = engines
        if target != oldTarget { clearInventory() }
        requestRefresh()
    }

    private func clearInventory() {
        version = nil
        containers = nil
        images = nil
        metrics = [:]
        reclaimableBytes = nil
        connectionIssue = nil
        containerIssue = nil
        imageIssue = nil
        operationResult = nil
    }

    func refresh() async {
        guard operation == nil else { return }
        let generation = UUID()
        refreshGeneration = generation
        isRefreshing = true
        defer { if refreshGeneration == generation { isRefreshing = false } }

        let installed: [ContainerEngine]
        do {
            let output = try await ssh.run(ContainerEngine.detectionCommand(for: platform), on: host)
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            installed = output.split(whereSeparator: \.isNewline).compactMap { ContainerEngine(rawValue: String($0)) }
        } catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            connectionIssue = error.localizedDescription
            return
        }
        let oldTarget = target
        installedEngines = installed
        let target = self.target
        if target != oldTarget { clearInventory() }
        guard installed.contains(target.engine) else {
            clearInventory()
            if installed.isEmpty {
                connectionIssue = SystemTool.containers.unavailableMessage
            } else {
                connectionIssue = String(localized: "\(target.engine.title) is unavailable on this host.")
            }
            return
        }

        connectionIssue = nil
        async let runningVersion = ssh.run(target.versionCommand, on: host)
        async let listedContainers = fetchContainers(target)
        async let listedImages = fetchImages(target)
        async let diskUsage = fetchDiskUsage(target)

        let containerResult = await listedContainers
        let imageResult = await listedImages
        let version = try? await runningVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, generation == refreshGeneration, target == self.target else { return }
        self.version = version?.isEmpty == false ? version : nil
        updateContainers(containerResult)
        switch imageResult {
        case .success(let images):
            self.images = images
            imageIssue = nil
        case .failure(let error):
            images = nil
            imageIssue = error.localizedDescription
        }
        isRefreshing = false

        let bytes = await diskUsage
        guard !Task.isCancelled, generation == refreshGeneration, target == self.target else { return }
        reclaimableBytes = bytes
    }

    func pollContainers(_ target: ContainerTarget) async {
        while !Task.isCancelled && target == self.target {
            if !isRefreshing, operation == nil {
                let revision = refreshID
                // The full refresh already supplied the first inventory.
                await sampleMetrics(target, revision: revision)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled, target == self.target else { return }
                if !isRefreshing, operation == nil, revision == refreshID {
                    let result = await fetchContainers(target)
                    guard !Task.isCancelled, target == self.target, revision == refreshID, operation == nil else { return }
                    updateContainers(result)
                }
            } else {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func perform(_ arguments: [String], title: String, target: ContainerTarget, timeout: TimeInterval = 90) {
        guard canOperate else { return }
        performCommand(arguments, title: title, target: target, timeout: timeout)
    }

    func createNetwork(_ arguments: [String], target: ContainerTarget) {
        performCommand(["network"] + arguments, title: String(localized: "Create Network"), target: target, timeout: 90)
    }

    func removeNetwork(_ network: ManagedContainerNetwork, target: ContainerTarget) {
        guard network.canRemove(on: target.engine) else { return }
        performCommand(["network", "rm", "--", network.id], title: String(localized: "Remove Network"),
                       target: target, timeout: 90)
    }

    private func performCommand(_ arguments: [String], title: String, target: ContainerTarget, timeout: TimeInterval) {
        performOperation(title, target: target) {
            let output = try await self.ssh.run(target.command(arguments) + " 2>&1", on: self.host, timeout: timeout)
            return (output, false)
        }
    }

    func listNetworks(on target: ContainerTarget) async throws -> [ManagedContainerNetwork] {
        let output = try await ssh.run(target.networksCommand, on: host, timeout: 8)
        return try ContainerOutput.rows(output, columns: 4, map: ManagedContainerNetwork.init)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func namesForRunForm(_ kind: String, target: ContainerTarget) async -> [String] {
        let command = target.inventoryCommand([kind, "ls"], fields: ["Name"])
        guard let output = try? await ssh.run(command, on: host, timeout: 8),
              let names = try? ContainerOutput.rows(output, columns: 1, map: { $0[0] }) else { return [] }
        return Set(names).sorted()
    }

    func inspect(_ id: String, target: ContainerTarget, kind: ContainerInspectionKind) async throws -> ContainerInspectionDocument {
        let command = target.command([kind.rawValue, "inspect", "--", id])
        let output = try await ssh.run(command, on: host)
        try Task.checkCancellation()
        return try ContainerInspectionDocument(rawJSON: output, kind: kind)
    }

    func cleanupPreview(_ kind: ContainerCleanup, target: ContainerTarget, includesMore: Bool) async throws -> ContainerCleanupPlan {
        try await ContainerCleanupPlan.load(kind, target: target, includesMore: includesMore) { command in
            try await ssh.run(command, on: host, timeout: 30)
        }
    }

    func cleanUp(_ plan: ContainerCleanupPlan, target: ContainerTarget) {
        guard canOperate, !plan.items.isEmpty else { return }
        performOperation(String(localized: plan.kind.title), target: target) {
            let current = try await self.cleanupPreview(plan.kind, target: target, includesMore: plan.includesMore)
            guard plan.matches(current) else {
                throw MacTernError(message: String(localized: "The cleanup list changed. Review it again before removing anything."))
            }
            var output: [String] = []
            for command in plan.removalCommands(on: target) {
                do {
                    output.append(try await self.ssh.run(command, on: self.host, timeout: 120))
                } catch {
                    output.append(error.localizedDescription)
                    output.append(String(localized: "Some items may have been removed. Review the cleanup list before retrying."))
                    return (output.joined(separator: "\n"), true)
                }
            }
            return (output.joined(separator: "\n"), false)
        }
    }

    private func performOperation(_ title: String, target: ContainerTarget,
                                  run: @escaping () async throws -> (output: String, failed: Bool)) {
        guard canManageNetworks, target == self.target else { return }
        operation = title
        operationResult = nil
        Task {
            defer {
                operation = nil
                requestRefresh()
            }
            do {
                let result = try await run()
                operationResult = OperationResult(title: title, output: result.output, failed: result.failed)
            } catch {
                operationResult = OperationResult(title: title, output: error.localizedDescription, failed: true)
            }
        }
    }

    func readLogs(_ id: String, target: ContainerTarget, lines: ContainerLogLines, timestamps: Bool) async throws -> String {
        let byteLimit = lines.byteLimit
        let command = target.logsCommand(id, lines: lines.tailLines(byteLimit: byteLimit), timestamps: timestamps) + " 2>&1"
        guard let byteLimit else { return try await ssh.run(command, on: host) }
        let output = try await ssh.runOutput(command, on: host, timeout: 45, stdoutTailLimit: byteLimit + 1)
        try output.checkStatus()
        return ContainerLogLines.decodeTail(output.stdout, byteLimit: byteLimit)
    }

    private func fetchContainers(_ target: ContainerTarget) async -> Result<[ManagedContainer], Error> {
        do {
            let output = try await ssh.run(target.containersCommand, on: host)
            return .success(try ContainerOutput.rows(output, columns: 8, map: ManagedContainer.init))
        } catch { return .failure(error) }
    }

    private func updateContainers(_ result: Result<[ManagedContainer], Error>) {
        switch result {
        case .success(let containers):
            if self.containers != containers { self.containers = containers }
            containerIssue = nil
        case .failure(let error):
            containers = nil
            metrics = [:]
            containerIssue = error.localizedDescription
        }
    }

    private func fetchImages(_ target: ContainerTarget) async -> Result<[ManagedImage], Error> {
        do {
            let output = try await ssh.run(target.imagesCommand, on: host)
            let rows = try ContainerOutput.rows(output, columns: 5, map: ManagedImage.init)
            var seen: Set<ManagedImage.ID> = []
            return .success(rows.filter { seen.insert($0.id).inserted })
        } catch { return .failure(error) }
    }

    private func fetchDiskUsage(_ target: ContainerTarget) async -> Int64? {
        guard let output = try? await ssh.run(target.diskUsageCommand, on: host, timeout: 45) else { return nil }
        return try? ContainerOutput.reclaimableBytes(output)
    }

    private func sampleMetrics(_ target: ContainerTarget, revision: UUID) async {
        guard containers?.contains(where: { $0.state == .running }) == true else {
            metrics = [:]
            return
        }
        let output = try? await ssh.run(target.statsCommand, on: host, timeout: 8)
        guard !Task.isCancelled, target == self.target, revision == refreshID, operation == nil else { return }
        let rows = output.flatMap { output in
            try? ContainerOutput.rows(output, columns: 4) { (String($0[0].prefix(12)), ContainerMetrics($0)) }
        }
        let sample = Dictionary(rows ?? [], uniquingKeysWith: { first, _ in first })
        if metrics != sample { metrics = sample }
    }
}

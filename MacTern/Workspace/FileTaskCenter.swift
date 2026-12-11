import Foundation
import Observation

@MainActor @Observable
final class FileTaskCenter {
    struct Work: Codable, Identifiable {
        let id: UUID
        let hostIdentity: String
        let kind: RemoteFileTaskKind
        let name: String
        let total: Int
        let transfer: FileTransferRequest?
    }

    struct Record: Identifiable {
        enum Phase {
            case preparing, running, paused, discarding, finished, failed, cancelled
        }

        let work: Work
        var phase = Phase.preparing
        var processed = 0
        var fraction: Double?
        var detail = ""
        var waitingForSSH = false
        var transferredBytes: UInt64 = 0
        var totalBytes: UInt64?
        var requiresRestart = false

        var id: UUID { work.id }
        var isActive: Bool { phase == .preparing || phase == .running }
    }

    private static let preference = "remoteFileTasks.v1"
    private static let transferPreference = "fileTransferTasks.v1"
    private struct SavedTransfer: Codable {
        let work: Work
        let bytes: UInt64
        let totalBytes: UInt64?
        let discarding: Bool
        let requiresRestart: Bool
        let detail: String
    }
    private var records: [Record]
    private let defaults: UserDefaults
    @ObservationIgnored private var submitting: Set<UUID> = []
    @ObservationIgnored private var missingPolls: [UUID: Int] = [:]
    @ObservationIgnored private var completions: [UUID: @MainActor (Set<Int>) -> Void] = [:]
    @ObservationIgnored private var transfers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var transferAttempts: [UUID: UUID] = [:]
    @ObservationIgnored private var discardRequests: Set<UUID> = []
    @ObservationIgnored private var lastProgressSave: [UUID: Date] = [:]
    private let transferDirectory: URL

    init(defaults: UserDefaults = .standard,
         transferDirectory: URL = URL.applicationSupportDirectory.appendingPathComponent("MacTern/FileTransfers", isDirectory: true)) {
        self.defaults = defaults
        self.transferDirectory = transferDirectory
        let saved = defaults.data(forKey: Self.preference)
            .flatMap { try? JSONDecoder().decode([Work].self, from: $0) } ?? []
        let pending = defaults.data(forKey: Self.transferPreference)
            .flatMap { try? JSONDecoder().decode([SavedTransfer].self, from: $0) } ?? []
        records = pending.map { item in
            var record = Record(work: item.work, phase: item.discarding ? .discarding : .paused)
            record.transferredBytes = item.bytes
            record.totalBytes = item.totalBytes
            record.requiresRestart = item.requiresRestart
            record.detail = item.detail
            if let total = item.totalBytes, total > 0 { record.fraction = min(Double(item.bytes) / Double(total), 1) }
            return record
        } + saved.filter { $0.total > 0 }.map { Record(work: $0) }
    }

    func tasks(for host: HostProfile) -> [Record] {
        let identity = OpenSSH.profileIdentity(host)
        return records.filter { $0.work.hostIdentity == identity }
    }

    func saveProgressBeforeQuit() {
        save()
    }

    func connectionDidClose(for host: HostProfile) {
        for item in tasks(for: host) where item.isActive {
            missingPolls[item.id] = nil
            update(item.id) { $0.waitingForSSH = true }
            transfers[item.id]?.cancel()
        }
    }

    @discardableResult
    func start(_ plan: RemoteFileTaskPlan, using shell: RemoteFileShell,
               completion: @escaping @MainActor (Set<Int>) -> Void) -> UUID {
        let id = UUID()
        let work = Work(id: id, hostIdentity: OpenSSH.profileIdentity(shell.host),
                        kind: plan.kind, name: plan.name, total: plan.steps.count, transfer: nil)
        records.insert(Record(work: work), at: 0)
        submitting.insert(id)
        completions[id] = completion
        save()
        Task {
            defer { submitting.remove(id) }
            do {
                try await shell.startFileTask(plan, id: id)
            } catch let error as RemoteFileTaskRejected {
                finish(id, succeeded: 0, detail: error.localizedDescription, items: [])
            } catch let error as SSHAdministratorFailure {
                finish(id, succeeded: 0, detail: error.localizedDescription, items: [])
            } catch {
                // The connection may have gone away after submission. Look up this same ID on reconnect.
                update(id) { $0.waitingForSSH = true }
            }
        }
        return id
    }

    func poll(using shell: RemoteFileShell) async -> Bool {
        var didFinish = false
        for item in tasks(for: shell.host) where item.work.transfer == nil && item.isActive && !submitting.contains(item.id) {
            guard !Task.isCancelled else { return didFinish }
            do {
                let snapshot = try await shell.fileTaskStatus(item.id)
                try Task.checkCancellation()
                let unavailableLimit: Int?
                switch snapshot {
                case .missing: unavailableLimit = 3
                case .preparing: unavailableLimit = 15
                default: unavailableLimit = nil
                }
                if let unavailableLimit {
                    let count = missingPolls[item.id, default: 0] + 1
                    missingPolls[item.id] = count
                    if count >= unavailableLimit {
                        finish(item.id, succeeded: 0,
                               detail: String(localized: "The remote host could not confirm this task."), items: [])
                    }
                    continue
                }
                missingPolls[item.id] = nil
                update(item.id) { $0.waitingForSSH = false }
                switch snapshot {
                case .missing, .preparing: break
                case .working(let processed, let percentOfItem):
                    let done = min(max(processed, 0), item.work.total)
                    update(item.id) {
                        $0.phase = .running
                        $0.processed = done
                        if done > 0 || percentOfItem != nil {
                            let partial = Double(min(max(percentOfItem ?? 0, 0), 95)) / 100
                            let fraction = (Double(done) + partial) / Double(item.work.total)
                            $0.fraction = max($0.fraction ?? 0, min(fraction, 0.99))
                        }
                    }
                case .finished(let succeeded, let detail, let items):
                    finish(item.id, succeeded: succeeded, detail: detail, items: items)
                    didFinish = true
                    await shell.removeFinishedFileTask(item.id)
                }
            } catch {
                guard !Task.isCancelled else { return didFinish }
                update(item.id) { $0.waitingForSSH = true }
                // Avoid making the same disconnected SSH request again for every task.
                break
            }
        }
        for item in tasks(for: shell.host) where item.phase == .discarding && transfers[item.id] == nil {
            guard !Task.isCancelled else { break }
            if let job = item.work.transfer { await discard(item.id, job: job, using: shell) }
        }
        return didFinish
    }

    func enqueue(_ job: FileTransferRequest, using shell: RemoteFileShell,
                 completion: @escaping @MainActor (Set<Int>) -> Void) throws {
        let identity = OpenSSH.profileIdentity(shell.host)
        let pending = tasks(for: shell.host).filter { $0.isActive || $0.phase == .paused || $0.phase == .discarding }
        guard !pending.contains(where: { record in
            guard let other = record.work.transfer, other.direction == job.direction else { return false }
            return job.direction == .upload ? job.remote == other.remote : job.local.standardizedFileURL == other.local.standardizedFileURL
        }) else {
            throw MacTernError(message: String(localized: "A transfer to this location already exists in File Tasks."))
        }
        let work = Work(id: UUID(), hostIdentity: identity, kind: job.kind, name: job.name, total: 1, transfer: job)
        records.insert(Record(work: work), at: 0)
        resume(work.id, using: shell, completion: completion)
    }

    func resume(_ id: UUID, using shell: RemoteFileShell,
                completion: @escaping @MainActor (Set<Int>) -> Void) {
        guard transfers[id] == nil, let record = tasks(for: shell.host).first(where: { $0.id == id }),
              record.phase == .preparing || record.phase == .paused,
              let job = record.work.transfer else { return }
        guard job.canResume(using: shell.administrator) else {
            update(id) { $0.detail = FileTransferFailure.changedPermissions.localizedDescription }
            return
        }
        completions[id] = completion
        let attempt = UUID()
        transferAttempts[id] = attempt
        update(id) {
            $0.phase = .preparing
            $0.detail = ""
            $0.waitingForSSH = false
        }
        save()
        transfers[id] = Task { [self] in
            let report: @Sendable (FileTransferProgress) -> Void = { [weak self] sample in
                Task { @MainActor in
                    guard self?.transferAttempts[id] == attempt else { return }
                    self?.updateTransferProgress(id, sample)
                }
            }
            do {
                if record.requiresRestart {
                    try await removeTransferData(id, job: job, using: shell)
                    update(id) {
                        $0.requiresRestart = false
                        $0.transferredBytes = 0
                        $0.fraction = nil
                    }
                    save()
                }
                let manifest = try transferManifest(id)
                if job.packing != nil {
                    try await shell.runPackedFileTransfer(job, id: id, manifest: manifest, progress: report)
                } else if job.usesSFTP {
                    try await SFTPClient(host: shell.host, ssh: shell.ssh)
                        .transfer(job, id: id, manifest: manifest, progress: report)
                } else {
                    try await shell.runFileTransfer(job, id: id, manifest: manifest, progress: report)
                }
                try? removeTransferManifests(manifest)
                finish(id, succeeded: 1, detail: "", items: [1])
            } catch {
                if discardRequests.contains(id) {
                    update(id) { $0.phase = .discarding }
                } else {
                    let disconnected = !(await shell.ssh.isConnected(to: shell.host))
                    update(id) {
                        $0.phase = .paused
                        $0.waitingForSSH = $0.waitingForSSH || disconnected
                        $0.requiresRestart = $0.requiresRestart || ((!job.isDirectory || job.packing != nil)
                            && (error as? FileTransferFailure) == .sourceChanged)
                        if !Task.isCancelled {
                            $0.detail = Self.transferError(error, administrator: shell.isRoot || job.administrator != nil)
                        }
                    }
                    completions[id] = nil
                }
            }
            transfers[id] = nil
            transferAttempts[id] = nil
            discardRequests.remove(id)
            lastProgressSave[id] = nil
            save()
            if records.first(where: { $0.id == id })?.phase == .discarding {
                await Task.detached { await self.discard(id, job: job, using: shell) }.value
            }
        }
    }

    func pause(_ id: UUID) { transfers[id]?.cancel() }

    func cancel(_ id: UUID, using shell: RemoteFileShell) {
        guard let record = tasks(for: shell.host).first(where: { $0.id == id }),
              let job = record.work.transfer, record.isActive || record.phase == .paused else { return }
        if let transfer = transfers[id] {
            discardRequests.insert(id)
            update(id) { $0.phase = .discarding }
            save()
            transfer.cancel()
        } else {
            update(id) { $0.phase = .discarding }
            save()
            Task { await discard(id, job: job, using: shell) }
        }
    }

    private func updateTransferProgress(_ id: UUID, _ sample: FileTransferProgress) {
        guard records.contains(where: { $0.id == id && $0.isActive }) else { return }
        update(id) {
            $0.phase = .running
            $0.transferredBytes = sample.bytes
            $0.totalBytes = sample.total
            if let total = sample.total, total > 0 { $0.fraction = min(Double(sample.bytes) / Double(total), 0.99) }
        }
        let now = Date()
        if now.timeIntervalSince(lastProgressSave[id] ?? .distantPast) >= 2 {
            lastProgressSave[id] = now
            save()
        }
    }

    private func transferManifest(_ id: UUID) throws -> URL {
        try FileManager.default.createDirectory(at: transferDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return transferDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    private func removeTransferData(_ id: UUID, job: FileTransferRequest, using shell: RemoteFileShell) async throws {
        if job.packing != nil {
            try await shell.discardPackedFileTransfer(job, id: id, manifest: transferManifest(id))
        } else if job.usesSFTP {
            try await SFTPClient(host: shell.host, ssh: shell.ssh).discardTransfer(job, id: id)
        } else {
            try await shell.discardFileTransfer(job, id: id)
        }
        try removeTransferManifests(transferManifest(id))
    }

    private func removeTransferManifests(_ manifest: URL) throws {
        for file in [manifest, manifest.appendingPathExtension("publication")] where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    private func discard(_ id: UUID, job: FileTransferRequest, using shell: RemoteFileShell) async {
        guard discardRequests.insert(id).inserted else { return }
        defer { discardRequests.remove(id) }
        do {
            try await removeTransferData(id, job: job, using: shell)
            update(id) { $0.phase = .cancelled; $0.detail = "" }
            completions[id] = nil
            trimHistory()
        } catch {
            update(id) { $0.detail = error.localizedDescription }
            save()
        }
    }

    private static func transferError(_ error: Error, administrator: Bool) -> String {
        guard !administrator, RemoteFileFailure.isPermissionDenied(error) else { return error.localizedDescription }
        return error.localizedDescription + "\n\n" + String(localized: "Try enabling Administrator Permissions and retrying.")
    }

    private func trimHistory() {
        var kept = 0
        records.removeAll {
            guard !$0.isActive, $0.phase != .paused, $0.phase != .discarding else { return false }
            kept += 1
            return kept > 20
        }
        save()
    }

    private func finish(_ id: UUID, succeeded: Int, detail: String, items: Set<Int>) {
        update(id) {
            let complete = succeeded == $0.work.total
            $0.phase = complete ? .finished : .failed
            $0.processed = min(max(succeeded, 0), $0.work.total)
            $0.fraction = Double($0.processed) / Double($0.work.total)
            $0.detail = detail
            $0.waitingForSSH = false
        }
        missingPolls[id] = nil
        let completion = completions.removeValue(forKey: id)
        completion?(items)
        trimHistory()
    }

    private func update(_ id: UUID, _ change: (inout Record) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        change(&records[index])
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(records.filter { $0.work.transfer == nil && $0.isActive }.map(\.work)),
                     forKey: Self.preference)
        let pending = records.compactMap { record -> SavedTransfer? in
            guard record.work.transfer != nil, record.isActive || record.phase == .paused || record.phase == .discarding else { return nil }
            return SavedTransfer(work: record.work, bytes: record.transferredBytes, totalBytes: record.totalBytes,
                                 discarding: record.phase == .discarding || discardRequests.contains(record.id),
                                 requiresRestart: record.requiresRestart, detail: record.detail)
        }
        defaults.set(try? JSONEncoder().encode(pending), forKey: Self.transferPreference)
    }
}

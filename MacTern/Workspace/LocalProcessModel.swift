import AppKit
import Observation

@MainActor @Observable
final class LocalProcessModel {
    private let client = LocalProcessClient()

    private(set) var processes: [LocalProcess] = []
    private(set) var applicationIcons: [LocalProcess.ID: NSImage] = [:]
    private(set) var hasLoaded = false
    private(set) var isAdministrator = false
    private(set) var isAuthorizing = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private(set) var isTerminating = false
    private(set) var readIssue: String?
    var operationIssue: String?

    func poll(every interval: Duration) async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let nextRefresh = clock.now.advanced(by: interval)
            await refresh()
            do {
                try await clock.sleep(until: nextRefresh)
            } catch {
                return
            }
        }
    }

    func refresh() async {
        guard !isAuthorizing, !Task.isCancelled else { return }
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task {
            defer { refreshTask = nil }
            await readSnapshot()
        }
        refreshTask = task
        await task.value
    }

    private func readSnapshot() async {
        let administrator = isAdministrator
        do {
            let rows = try await client.read(administrator: administrator)
            if administrator == isAdministrator, !isAuthorizing { update(rows) }
        } catch is CancellationError {
            return
        } catch {
            if administrator, error is MacTernError {
                isAdministrator = false
                if let rows = try? await client.read(administrator: false) { update(rows) }
            }
            readIssue = error.localizedDescription
        }
    }

    func authorize() async {
        do {
            try await startAdministratorSession()
        } catch is CancellationError {
            return
        } catch {
            operationIssue = error.localizedDescription
        }
    }

    func terminate(_ process: LocalProcess, signal: LocalProcessSignal) async {
        guard process.canTerminate, !isTerminating, !isAuthorizing else { return }
        isTerminating = true
        defer { isTerminating = false }
        do {
            if signal == .quit {
                try LocalProcessInventory.checkIdentity(process.id)
                if NSRunningApplication(processIdentifier: process.pid)?.terminate() == true { return }
            }
            do {
                try await client.signal(signal, to: process.id, administrator: false)
            } catch let error as POSIXError where error.code == .EPERM || error.code == .EACCES {
                try await startAdministratorSession()
                try await client.signal(signal, to: process.id, administrator: true)
            }
            await refresh()
        } catch is CancellationError {
            return
        } catch let error as POSIXError where error.code == .ESRCH {
            operationIssue = String(localized: "This process has already exited.")
            await refresh()
        } catch {
            if isAdministrator, error is MacTernError {
                isAdministrator = false
                await refresh()
            }
            operationIssue = error.localizedDescription
        }
    }

    private func startAdministratorSession() async throws {
        guard !isAdministrator, !isAuthorizing else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }
        let rows = try await client.authorize()
        isAdministrator = true
        update(rows)
    }

    private func update(_ rows: [LocalProcess]) {
        let applications = NSWorkspace.shared.runningApplicationsByPID
        applicationIcons = rows.reduce(into: [:]) { icons, process in
            guard let application = applications[process.pid] else { return }
            icons[process.id] = applicationIcons[process.id] ?? application.icon
        }
        processes = rows
        hasLoaded = true
        readIssue = nil
    }
}

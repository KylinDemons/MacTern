import Foundation
import Observation

@MainActor @Observable
final class MACVendorRegistryStore {
    static let shared = MACVendorRegistryStore()

    struct Snapshot: Sendable {
        let registry: MACVendorRegistry
        let downloadedAt: Date?
    }

    private struct DownloadedSnapshot: Codable, Sendable {
        let registry: MACVendorRegistry
        let downloadedAt: Date
    }

    private let cacheURL: URL
    private let initialLoad: Task<Snapshot, Error>
    private(set) var snapshot: Snapshot?
    private(set) var isUnavailable = false
    private(set) var isUpdating = false
    private(set) var downloadedTables = 0
    private(set) var updateFailure: String?

    init(cacheURL: URL = URL.applicationSupportDirectory.appending(path: "MacTern/IEEERegistry.plist"),
         bundledURL: URL? = Bundle.main.url(forResource: "IEEEMACAssignments", withExtension: "tsv")) {
        self.cacheURL = cacheURL
        initialLoad = Task.detached(priority: .utility) {
            if let data = try? Data(contentsOf: cacheURL),
               let cached = try? PropertyListDecoder().decode(DownloadedSnapshot.self, from: data) {
                return Snapshot(registry: cached.registry, downloadedAt: cached.downloadedAt)
            }
            guard let bundledURL else { throw CocoaError(.fileNoSuchFile) }
            let registry = try MACVendorRegistry(data: Data(contentsOf: bundledURL))
            return Snapshot(registry: registry, downloadedAt: nil)
        }
    }

    func load() async throws -> Snapshot {
        if let snapshot { return snapshot }
        do {
            let loaded = try await initialLoad.value
            if let snapshot { return snapshot }
            snapshot = loaded
            return loaded
        } catch {
            if let snapshot { return snapshot }
            isUnavailable = true
            throw error
        }
    }

    func refresh() async {
        guard !isUpdating else { return }
        isUpdating = true
        downloadedTables = 0
        updateFailure = nil
        defer { isUpdating = false }
        do {
            let updated = try await Task.detached(priority: .utility) { [cacheURL, self] in
                try await Self.downloadAndSave(to: cacheURL) { count in self.downloadedTables = count }
            }.value
            snapshot = updated
            isUnavailable = false
        } catch {
            updateFailure = error.localizedDescription
        }
    }

    private nonisolated static func downloadAndSave(
        to cacheURL: URL, reportProgress: @MainActor @Sendable (Int) -> Void
    ) async throws -> Snapshot {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        typealias Block = MACVendorRegistry.Block
        let entries = try await withThrowingTaskGroup(of: (Block, [UInt64: String]).self) { group in
            for block in Block.allCases {
                group.addTask {
                    let url = block.downloadURL
                    let (file, response) = try await session.download(from: url)
                    defer { try? FileManager.default.removeItem(at: file) }
                    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                          response.url?.scheme == "https", response.url?.host() == url.host() else {
                        throw URLError(.badServerResponse)
                    }
                    let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard (1...32 * 1024 * 1024).contains(size) else {
                        throw URLError(.dataLengthExceedsMaximum)
                    }
                    let entries = try IEEERegistryCSV.entries(from: Data(contentsOf: file), block: block)
                    return (block, entries)
                }
            }
            var entries: [Block: [UInt64: String]] = [:]
            for try await (block, table) in group {
                entries[block] = table
                await reportProgress(entries.count)
            }
            return entries
        }

        let registry = try MACVendorRegistry(entries: entries)
        let downloaded = DownloadedSnapshot(registry: registry, downloadedAt: .now)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(downloaded)
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: cacheURL, options: .atomic)
        return Snapshot(registry: registry, downloadedAt: downloaded.downloadedAt)
    }
}

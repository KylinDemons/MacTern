import CryptoKit
import Darwin
import Foundation
import zlib

enum FileChecksum {
    enum Algorithm: String, CaseIterable, Sendable {
        case crc32 = "CRC-32"
        case crc64 = "CRC-64"
        case xxh64 = "XXH64"
        case md5 = "MD5"
        case sha1 = "SHA-1"
        case sha256 = "SHA-256"
        case sha384 = "SHA-384"
        case sha512 = "SHA-512"
        case sha3 = "SHA3-256"
        case blake2sp = "BLAKE2sp"

        var hexadecimalLength: Int {
            switch self {
            case .crc32: 8
            case .crc64, .xxh64: 16
            case .md5: 32
            case .sha1: 40
            case .sha256, .sha3, .blake2sp: 64
            case .sha384: 96
            case .sha512: 128
            }
        }

        fileprivate func makeHasher() -> any ChecksumHasher {
            switch self {
            case .crc32: CRC32Hasher()
            case .crc64: CRC64Hasher()
            case .xxh64: XXH64Hasher()
            case .md5: CryptoKitHasher<Insecure.MD5>()
            case .sha1: CryptoKitHasher<Insecure.SHA1>()
            case .sha256: CryptoKitHasher<SHA256>()
            case .sha384: CryptoKitHasher<SHA384>()
            case .sha512: CryptoKitHasher<SHA512>()
            case .sha3: SHA3Hasher()
            case .blake2sp: BLAKE2spHasher()
            }
        }
    }

    struct Digest: Sendable {
        let algorithm: Algorithm
        let value: String
    }

    struct Entry: Sendable {
        let path: String
        let outcome: Result<[Digest], any Error>
    }

    struct Verification: Sendable {
        enum Outcome: Sendable {
            case calculated(Digest)
            case missing
            case unreadable(String)
        }

        let path: String
        let expected: Digest
        let outcome: Outcome

        var actual: Digest? {
            if case .calculated(let digest) = outcome { return digest }
            return nil
        }
    }

    private enum Issue: LocalizedError {
        case unsupportedFileType

        var errorDescription: String? {
            String(localized: "Only regular files can be checksummed.")
        }
    }

    static func calculate(
        at source: URL,
        algorithms: [Algorithm],
        report: @escaping @MainActor @Sendable ([Entry]) -> Void
    ) async -> Bool {
        await runInBackground {
            await calculateInBackground(at: source, algorithms: algorithms, report: report)
        }
    }

    static func verify(
        _ files: [ChecksumManifest.File],
        in folder: URL,
        report: @escaping @MainActor @Sendable ([Verification]) -> Void
    ) async -> Bool {
        await runInBackground {
            await verifyInBackground(files, in: folder, report: report)
        }
    }

    private static func runInBackground(_ work: @escaping @Sendable () async -> Bool) async -> Bool {
        let worker = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func verifyInBackground(
        _ files: [ChecksumManifest.File],
        in folder: URL,
        report: @MainActor @Sendable ([Verification]) -> Void
    ) async -> Bool {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

        let root = Result { try openPath(folder.resolvingSymlinksInPath(), flags: O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) }
        defer { if case .success(let directory) = root { close(directory) } }
        var pending: [Verification] = []
        var lastReport = ContinuousClock.now

        for file in files {
            guard !Task.isCancelled else { break }
            do {
                let descriptor = try openRelativeFile(file.path, in: root.get())
                let actual = try hash(descriptor, algorithms: file.expected.map(\.algorithm))
                for (expected, actual) in zip(file.expected, actual) {
                    pending.append(Verification(path: file.path, expected: expected, outcome: .calculated(actual)))
                }
            } catch is CancellationError {
                break
            } catch {
                let failure = error as NSError
                let outcome: Verification.Outcome = failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)
                    ? .missing : .unreadable(error.localizedDescription)
                for expected in file.expected {
                    pending.append(Verification(path: file.path, expected: expected, outcome: outcome))
                }
            }
            if pending.count >= 128 || lastReport.duration(to: .now) >= .milliseconds(100) {
                await report(pending)
                pending.removeAll(keepingCapacity: true)
                lastReport = .now
            }
        }
        if !pending.isEmpty { await report(pending) }
        return Task.isCancelled
    }

    private static func calculateInBackground(
        at source: URL,
        algorithms: [Algorithm],
        report: @MainActor @Sendable ([Entry]) -> Void
    ) async -> Bool {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let root = source.resolvingSymlinksInPath()
        let rootName = source.lastPathComponent.isEmpty ? source.path : source.lastPathComponent
        let rootComponents = root.standardizedFileURL.pathComponents
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        var pending: [Entry] = []
        var lastReport = ContinuousClock.now

        func relativePath(_ url: URL) -> String {
            let components = url.standardizedFileURL.pathComponents
            guard components.starts(with: rootComponents) else { return url.path }
            let relative = components.dropFirst(rootComponents.count)
            return relative.isEmpty ? rootName : relative.joined(separator: "/")
        }

        do {
            try Task.checkCancellation()
            if try root.resourceValues(forKeys: keys).isDirectory == true {
                guard let files = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: Array(keys), options: [],
                    errorHandler: { url, error in
                        pending.append(Entry(path: relativePath(url), outcome: .failure(error)))
                        return !Task.isCancelled
                    }
                ) else {
                    throw CocoaError(.fileReadUnknown)
                }

                while !Task.isCancelled, let file = files.nextObject() as? URL {
                    let path = relativePath(file)
                    do {
                        let properties = try file.resourceValues(forKeys: keys)
                        if properties.isSymbolicLink == true {
                            files.skipDescendants()
                        } else if properties.isRegularFile == true {
                            let digests = try hash(file, algorithms: algorithms)
                            pending.append(Entry(path: path, outcome: .success(digests)))
                        }
                    } catch is CancellationError {
                        break
                    } catch {
                        pending.append(Entry(path: path, outcome: .failure(error)))
                    }
                    if !pending.isEmpty,
                       pending.count >= 128 || lastReport.duration(to: .now) >= .milliseconds(100) {
                        await report(pending)
                        pending.removeAll(keepingCapacity: true)
                        lastReport = .now
                    }
                }
            } else {
                let digests = try hash(root, algorithms: algorithms)
                pending.append(Entry(path: rootName, outcome: .success(digests)))
            }
        } catch is CancellationError {
            // Keep completed results when the user stops the batch.
        } catch {
            pending.append(Entry(path: rootName, outcome: .failure(error)))
        }

        if !pending.isEmpty { await report(pending) }
        return Task.isCancelled
    }

    private static func hash(_ url: URL, algorithms: [Algorithm]) throws -> [Digest] {
        try Task.checkCancellation()
        let descriptor = try openPath(url, flags: O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        return try hash(descriptor, algorithms: algorithms)
    }

    private static func openPath(_ url: URL, flags: Int32) throws -> Int32 {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            let descriptor = open(path, flags)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            return descriptor
        }
    }

    private static func openRelativeFile(_ path: String, in root: Int32) throws -> Int32 {
        let components = path.split(separator: "/")
        guard !path.hasPrefix("/"), !components.contains(".."), let leaf = components.last else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        var parent = root
        defer { if parent != root { close(parent) } }

        // Open each component from its parent descriptor so a link in the
        // manifest's path can never redirect the read outside the folder.
        for component in components.dropLast() {
            let directory = openat(parent, String(component), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard directory >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            if parent != root { close(parent) }
            parent = directory
        }
        let descriptor = openat(parent, String(leaf), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return descriptor
    }

    private static func hash(_ descriptor: Int32, algorithms: [Algorithm]) throws -> [Digest] {
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        try Task.checkCancellation()
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw Issue.unsupportedFileType
        }

        var hashers = algorithms.map { $0.makeHasher() }
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            chunk.withUnsafeBytes { bytes in
                for index in hashers.indices { hashers[index].update(bytes) }
            }
        }
        try Task.checkCancellation()
        return hashers.indices.map { index in
            Digest(algorithm: algorithms[index], value: hashers[index].finish())
        }
    }
}

private protocol ChecksumHasher {
    mutating func update(_ bytes: UnsafeRawBufferPointer)
    mutating func finish() -> String
}

private func hexadecimal(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    let characters = bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0x0f)]] }
    return String(decoding: characters, as: UTF8.self)
}

private struct CryptoKitHasher<Hasher: HashFunction>: ChecksumHasher {
    private var state = Hasher()

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        state.update(bufferPointer: bytes)
    }

    func finish() -> String {
        hexadecimal(state.finalize())
    }
}

private struct CRC32Hasher: ChecksumHasher {
    private var state: uLong = 0

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        state = crc32_z(state, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
    }

    func finish() -> String {
        String(format: "%08X", UInt32(truncatingIfNeeded: state))
    }
}

private struct CRC64Hasher: ChecksumHasher {
    private var state = UInt64.max

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        state = mactern_crc64_update(state, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
    }

    func finish() -> String {
        String(format: "%016llX", ~state)
    }
}

private struct XXH64Hasher: ChecksumHasher {
    private var state = MacTernXXH64()

    init() {
        mactern_xxh64_init(&state)
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        mactern_xxh64_update(&state, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
    }

    mutating func finish() -> String {
        String(format: "%016llX", mactern_xxh64_digest(&state))
    }
}

private struct SHA3Hasher: ChecksumHasher {
    private var state = sha3_ctx_t()

    init() {
        sha3_init(&state, 32)
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        sha3_update(&state, bytes.baseAddress, bytes.count)
    }

    mutating func finish() -> String {
        var digest = [UInt8](repeating: 0, count: 32)
        sha3_final(&digest, &state)
        return hexadecimal(digest)
    }
}

private struct BLAKE2spHasher: ChecksumHasher {
    private var state = blake2sp_state()

    init() {
        blake2sp_init(&state, 32)
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        blake2sp_update(&state, bytes.baseAddress, bytes.count)
    }

    mutating func finish() -> String {
        var digest = [UInt8](repeating: 0, count: 32)
        blake2sp_final(&state, &digest, digest.count)
        return hexadecimal(digest)
    }
}

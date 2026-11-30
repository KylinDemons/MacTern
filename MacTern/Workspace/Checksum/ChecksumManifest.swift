import Foundation

extension FileChecksum.Algorithm {
    var manifestExtension: String {
        self == .sha3 ? "sha3-256" : rawValue.lowercased().replacingOccurrences(of: "-", with: "")
    }
}

struct ChecksumManifest: Sendable {
    struct File: Sendable {
        let path: String
        var expected: [FileChecksum.Digest]
    }

    private struct Entry: Sendable {
        let path: String?
        let expected: FileChecksum.Digest
        let line: Int
        let hasDriveRoot: Bool
    }

    private enum Issue: LocalizedError {
        case invalidText
        case empty
        case invalidEntry(Int)
        case missingPath(Int)
        case invalidPath(Int)
        case noEntry(String)
        case ambiguousEntry(String)
        case conflictingChecksums(String)
        case invalidExportPath(String)
        case exportReplacesInput

        var errorDescription: String? {
            switch self {
            case .invalidText:
                String(localized: "The checksum file must be UTF-8 or UTF-16 text.")
            case .empty:
                String(localized: "The checksum file contains no checksums.")
            case .invalidEntry(let line):
                String(localized: "Line \(line) has an invalid or unsupported checksum entry.")
            case .missingPath(let line):
                String(localized: "Line \(line) must include a file path for batch verification.")
            case .invalidPath(let line):
                String(localized: "Line \(line) must use a relative path within the selected folder.")
            case .noEntry(let name):
                String(localized: "The checksum file has no entry for \(name).")
            case .ambiguousEntry(let name):
                String(localized: "The checksum file has more than one path for \(name).")
            case .conflictingChecksums(let path):
                String(localized: "The checksum file lists conflicting checksums for \(path).")
            case .invalidExportPath(let path):
                String(localized: "The checksum for \(path) could not be exported as a relative path.")
            case .exportReplacesInput:
                String(localized: "Choose a different location. The manifest would replace a file that was checksummed.")
            }
        }
    }

    private let entries: [Entry]

    static func write(
        _ records: [(path: String, digest: FileChecksum.Digest)], from source: URL, to destination: URL
    ) throws {
        guard !records.isEmpty else { throw Issue.empty }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        guard !replacesInput(destination, in: source, records: records) else { throw Issue.exportReplacesInput }

        var contents = ""
        for (path, digest) in records.sorted(by: { $0.path < $1.path }) {
            guard !path.hasPrefix("/"), !path.utf8.contains(0),
                  !path.split(separator: "/").contains(".."), !path.isEmpty else {
                throw Issue.invalidExportPath(path)
            }
            // A bare hyphen denotes standard input in checksum tools. An explicit
            // relative prefix also distinguishes drive-like names from Windows paths.
            let relative = path == "-" || hasDriveRoot(path) ? "./" + path : path
            let value = digest.value.lowercased()
            if relative.utf8.contains(where: { $0 == 92 || $0 == 10 || $0 == 13 }) {
                let escaped = relative
                    .replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
                    .replacingOccurrences(of: "\r", with: "\\r", options: .literal)
                    .replacingOccurrences(of: "\n", with: "\\n", options: .literal)
                contents += "\\\(value) *\(escaped)\n"
            } else {
                contents += "\(value) *\(relative)\n"
            }
        }
        try Data(contents.utf8).write(to: destination, options: .atomic)
    }

    private static func replacesInput(
        _ destination: URL, in source: URL, records: [(path: String, digest: FileChecksum.Digest)]
    ) -> Bool {
        let output = destination.resolvingSymlinksInPath().standardizedFileURL
        let root = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let location = output.pathComponents
        let keys: Set<URLResourceKey> = [.volumeSupportsCaseSensitiveNamesKey]
        let caseSensitive = (try? output.deletingLastPathComponent().resourceValues(forKeys: keys))?.volumeSupportsCaseSensitiveNames
        func equal(_ lhs: String, _ rhs: String) -> Bool {
            caseSensitive == true ? lhs == rhs : lhs.caseInsensitiveCompare(rhs) == .orderedSame
        }
        guard location.starts(with: root, by: equal) else { return false }
        let relative = location.dropFirst(root.count).joined(separator: "/")
        return relative.isEmpty || records.contains { equal($0.path, relative) }
    }

    init(contentsOf url: URL, preferredAlgorithm: FileChecksum.Algorithm?) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = url.resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Issue.invalidText
        }
        let data = try Data(contentsOf: file)
        let decoded: String?
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            decoded = String(data: data, encoding: .utf16)
        } else {
            decoded = String(data: data, encoding: .utf8)
        }
        guard let decoded, !decoded.utf8.contains(0) else { throw Issue.invalidText }
        let contents = decoded.first == "\u{FEFF}" ? decoded.dropFirst() : decoded[...]
        let filenameAlgorithm = Self.algorithm(forManifestName: url.lastPathComponent)
        var entries: [Entry] = []
        let lines = contents.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
        for (index, raw) in lines.enumerated() {
            try Task.checkCancellation()
            let line = raw.drop(while: \.isWhitespace)
            if line.isEmpty || line.first == "#" || line.first == ";" { continue }
            guard let entry = Self.parse(line, number: index + 1, hint: filenameAlgorithm, preferred: preferredAlgorithm) else {
                throw Issue.invalidEntry(index + 1)
            }
            entries.append(entry)
        }
        guard !entries.isEmpty else { throw Issue.empty }
        self.entries = entries
    }

    func expectedChecksum(for file: URL, preferredAlgorithm: FileChecksum.Algorithm?) throws -> FileChecksum.Digest {
        if entries.count == 1, let entry = entries.first, entry.path == nil {
            return entry.expected
        }
        let selectedPath = file.standardizedFileURL.pathComponents
        let filename = file.lastPathComponent
        let named = entries.filter { $0.path?.split(separator: "/").last.map(String.init) == filename }
        guard !named.isEmpty else { throw Issue.noEntry(filename) }

        // Prefer the most specific path that agrees with the selected file. A unique
        // basename also works for files downloaded without their original directories.
        var candidates = named
        var specificity = 0
        for entry in named {
            guard let path = entry.path else { continue }
            let components = path.split(separator: "/").map(String.init)
            guard selectedPath.suffix(components.count).elementsEqual(components) else { continue }
            if components.count > specificity {
                specificity = components.count
                candidates = [entry]
            } else if components.count == specificity {
                candidates.append(entry)
            }
        }
        guard Set(candidates.compactMap(\.path)).count == 1 else { throw Issue.ambiguousEntry(filename) }
        var checksums: [FileChecksum.Digest] = []
        for candidate in candidates {
            try Self.add(candidate.expected, to: &checksums, for: filename)
        }
        return checksums.first { $0.algorithm == preferredAlgorithm } ?? checksums[0]
    }

    func filesToVerify() throws -> [File] {
        var files: [File] = []
        var indices: [String: Int] = [:]
        for entry in entries {
            try Task.checkCancellation()
            guard let path = entry.path else { throw Issue.missingPath(entry.line) }
            let components = path.split(separator: "/")
            guard !path.hasPrefix("/"), !entry.hasDriveRoot, !components.contains(".."), !components.isEmpty else {
                throw Issue.invalidPath(entry.line)
            }
            if let index = indices[path] {
                try Self.add(entry.expected, to: &files[index].expected, for: path)
            } else {
                indices[path] = files.count
                files.append(File(path: path, expected: [entry.expected]))
            }
        }
        return files
    }

    private static func add(_ digest: FileChecksum.Digest, to digests: inout [FileChecksum.Digest], for path: String) throws {
        if let existing = digests.first(where: { $0.algorithm == digest.algorithm }) {
            guard existing.value == digest.value else { throw Issue.conflictingChecksums(path) }
        } else {
            digests.append(digest)
        }
    }

    private static func parse(
        _ raw: Substring, number: Int, hint: FileChecksum.Algorithm?, preferred: FileChecksum.Algorithm?
    ) -> Entry? {
        let escaped = raw.first == "\\"
        let line = escaped ? raw.dropFirst() : raw
        let value: Substring
        let path: Substring
        let algorithm: FileChecksum.Algorithm?
        let scalars = line.unicodeScalars
        let prefix = scalars.prefix { !$0.properties.isWhitespace }
        let token = Substring(String(prefix))
        if isHexadecimal(token) {
            value = token
            let separator = scalars.dropFirst(prefix.count)
            var filename = separator.dropFirst()
            // GNU text and binary mode use one extra flag character between the
            // checksum and the literal filename.
            if separator.first == " ", filename.first == " " || filename.first == "*" {
                filename = filename.dropFirst()
            }
            path = Substring(String(filename))
            algorithm = hint ?? inferAlgorithm(length: value.utf8.count, preferred: preferred)
        } else {
            guard let start = line.firstIndex(of: "("), let equals = line.lastIndex(of: "="), start < equals else {
                return nil
            }
            let prefix = line[..<start].trimmingCharacters(in: .whitespaces)
            let name = line[line.index(after: start)..<equals].reversed().drop(while: \.isWhitespace)
            guard name.first == ")" else { return nil }
            path = Substring(String(name.dropFirst().reversed()))
            value = Substring(line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces))
            algorithm = Self.algorithm(named: prefix)
        }
        guard let algorithm, isHexadecimal(value), value.utf8.count == algorithm.hexadecimalLength else { return nil }
        let digest = FileChecksum.Digest(algorithm: algorithm, value: value.lowercased())
        if path.isEmpty {
            return escaped ? nil : Entry(path: nil, expected: digest, line: number, hasDriveRoot: false)
        }
        // Untagged Windows manifests may use backslashes as separators. A GNU
        // escaped line instead preserves literal backslashes in the filename.
        guard let name = escaped ? unescape(path) : String(path).replacingOccurrences(of: "\\", with: "/") else { return nil }
        let components = name.split(separator: "/").filter { $0 != "." }
        let normalized = (name.hasPrefix("/") ? "/" : "") + components.joined(separator: "/")
        guard !components.isEmpty else { return nil }
        return Entry(path: normalized, expected: digest, line: number, hasDriveRoot: hasDriveRoot(name))
    }

    private static func hasDriveRoot(_ path: String) -> Bool {
        guard let first = path.split(separator: "/").first else { return false }
        return first.utf8.count == 2 && first.last == ":"
    }

    private static func unescape(_ path: Substring) -> String? {
        var output = ""
        var scalars = path.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            if scalar == "\\" {
                switch scalars.next() {
                case "\\": output.append("\\")
                case "n": output.append("\n")
                case "r": output.append("\r")
                default: return nil
                }
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    private static func isHexadecimal(_ token: Substring) -> Bool {
        !token.isEmpty && token.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    private static func algorithm(forManifestName filename: String) -> FileChecksum.Algorithm? {
        for component in filename.split(separator: ".").reversed() {
            let name = component.lowercased()
            if let algorithm = algorithm(named: name) { return algorithm }
            for suffix in ["checksums", "checksum", "sums", "sum"] where name.hasSuffix(suffix) {
                let base = name.dropLast(suffix.count).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
                if let algorithm = algorithm(named: base) { return algorithm }
            }
        }
        return nil
    }

    private static func algorithm(named name: String) -> FileChecksum.Algorithm? {
        let normalized = name.lowercased().filter { $0 != "-" && $0 != "_" }
        if normalized == "sha2256" { return .sha256 }
        if normalized == "sha2384" { return .sha384 }
        if normalized == "sha2512" { return .sha512 }
        return FileChecksum.Algorithm.allCases.first { $0.rawValue.lowercased().filter { $0 != "-" } == normalized }
    }

    private static func inferAlgorithm(length: Int, preferred: FileChecksum.Algorithm?) -> FileChecksum.Algorithm? {
        if let preferred, preferred.hexadecimalLength == length { return preferred }
        let matching = FileChecksum.Algorithm.allCases.filter { $0.hexadecimalLength == length }
        if matching.count == 1 { return matching.first }
        // SHA-256 is the customary 64-digit untagged release checksum.
        return length == FileChecksum.Algorithm.sha256.hexadecimalLength ? .sha256 : nil
    }
}

import Foundation

extension RemoteFileShell {
    func runFileTransfer(_ job: FileTransferRequest, id: UUID, manifest: URL,
                         progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws {
        guard !job.isDirectory else { throw FileTransferFailure.unsupportedItem }
        let login = RemoteFileShell(host: host, ssh: ssh)
        let remoteStage = job.administratorID == nil ? job.remoteStage(id) : "/tmp/.mactern-transfer-data-\(id.uuidString.lowercased())"
        switch job.direction {
        case .upload:
            guard let version = try FileTransferDisk.metadata(job.local)?.version else {
                throw FileTransferFailure.sourceChanged
            }
            try FileTransferDisk.verifyManifest(version, at: manifest)
            guard try await fileTransferMetadata(job.remote) == nil else { throw RemoteFileFailure.destinationExists }
            try await login.ensureFileTransferStage(remoteStage)
            let item = RemoteDirectory.itemPath("item", in: remoteStage)
            let existing = try await login.fileTransferMetadata(item)
            guard existing == nil || existing?.kind == .file else { throw RemoteFileFailure.destinationExists }
            var offset = existing?.byteCount ?? 0
            if offset > version.size {
                offset = 0
            }
            if offset > 0 {
                if try await !login.compareTransferPrefix(job.local, remote: item, size: offset) { offset = 0 }
            }
            progress(.init(bytes: offset, total: version.size))
            let monitor = Task {
                while !Task.isCancelled {
                    if let staged = try? await login.fileTransferMetadata(item), !Task.isCancelled {
                        progress(.init(bytes: min(staged.byteCount, version.size), total: version.size))
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            defer { monitor.cancel() }
            let script = #"""
                [ ! -L "$1" ] || exit 70
                mkdir -- "$1.writer" 2>/dev/null || {
                    printf '%s\n' 'The previous transfer is still closing.' >&2; exit 1
                }
                trap 'rmdir -- "$1.writer"' EXIT
                trap 'exit 1' HUP INT TERM
                if [ "$2" -ne 0 ]; then
                    size=$(wc -c < "$1") || exit 1
                    [ "$size" -eq "$2" ] || exit 1
                fi
                if [ "$2" -eq 0 ]; then cat > "$1"; else cat >> "$1"; fi
                """#
            let result = try await login.run(script, [item, String(offset)], timeout: 3600,
                                             input: .file(job.local, offset: offset))
            try RemoteFileFailure.check(result)
            guard try FileTransferDisk.metadata(job.local)?.version == version,
                  try await login.fileTransferMetadata(item)?.byteCount == version.size else {
                throw FileTransferFailure.sourceChanged
            }
            try Task.checkCancellation()
            try await publishFileTransfer(item: item, to: job.remote, size: version.size, administrator: job.administratorID != nil)
            try? await login.removeFileTransferStage(remoteStage)
            progress(.init(bytes: version.size, total: version.size))
        case .download:
            guard let version = try await fileTransferMetadata(job.remote)?.version else {
                throw FileTransferFailure.sourceChanged
            }
            try FileTransferDisk.verifyManifest(version, at: manifest)
            guard try FileTransferDisk.metadata(job.local) == nil else { throw RemoteFileFailure.destinationExists }
            let stage = job.localStage(id)
            try FileTransferDisk.createDirectory(stage, privateDirectory: true)
            let item = stage.appendingPathComponent("item")
            let existing = try FileTransferDisk.metadata(item)
            guard existing == nil || existing?.kind == .file else { throw RemoteFileFailure.destinationExists }
            if existing == nil { try FileTransferDisk.createPartialFile(item) }
            var offset = existing?.byteCount ?? 0
            if offset > version.size {
                offset = 0
            }
            if offset > 0 {
                if try await !compareTransferPrefix(item, remote: job.remote, size: offset) { offset = 0 }
            }
            if offset == 0 {
                let output = try FileHandle(forWritingTo: item)
                defer { try? output.close() }
                try output.truncate(atOffset: 0)
            }
            progress(.init(bytes: offset, total: version.size))
            let monitor = Task {
                while !Task.isCancelled {
                    if let staged = try? FileTransferDisk.metadata(item), !Task.isCancelled {
                        progress(.init(bytes: min(staged.byteCount, version.size), total: version.size))
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            defer { monitor.cancel() }
            let script = #"""
                [ ! -L "$1" ] && [ -f "$1" ] || exit 70
                tail -c "+$2" "$1"
                """#
            try RemoteFileFailure.check(await run(script, [job.remote, String(offset + 1)], timeout: 3600,
                                                  outputFile: item, outputOffset: offset))
            guard try await fileTransferMetadata(job.remote)?.version == version,
                  try FileTransferDisk.metadata(item)?.byteCount == version.size else {
                throw FileTransferFailure.sourceChanged
            }
            try Task.checkCancellation()
            try FileTransferDisk.publish(item, to: job.local)
            try? FileManager.default.removeItem(at: stage)
            progress(.init(bytes: version.size, total: version.size))
        }
    }

    func discardFileTransfer(_ job: FileTransferRequest, id: UUID) async throws {
        let login = RemoteFileShell(host: host, ssh: ssh)
        if job.direction == .upload {
            let stage = job.administratorID == nil ? job.remoteStage(id) : "/tmp/.mactern-transfer-data-\(id.uuidString.lowercased())"
            try await login.removeFileTransferStage(stage)
        } else if try FileTransferDisk.metadata(job.localStage(id)) != nil {
            try FileManager.default.removeItem(at: job.localStage(id))
        }
    }

    func fileTransferMetadata(_ path: String) async throws -> FileTransferEntry? {
        let script = #"""
            if [ -L "$1" ]; then printf 'l'; exit 0; fi
            if [ -d "$1" ]; then printf 'd'; exit 0; fi
            if [ ! -e "$1" ]; then
                [ -x "${1%/*}/" ] && exit 64
                printf '%s\n' 'Permission denied' >&2; exit 1
            fi
            [ -f "$1" ] || exit 70
            stat -c 'f %s %Y %i %Z' "$1" 2>/dev/null || stat -f 'f %z %m %i %c' "$1"
            """#
        let result = try await run(script, [path])
        if result.status == 64 { return nil }
        if result.status == 70 { throw FileTransferFailure.unsupportedItem }
        let fields = try result.checkedText().split(whereSeparator: \.isWhitespace)
        switch fields.first {
        case "d": return .init(components: [], kind: .directory)
        case "l": return .init(components: [], kind: .symbolicLink)
        default: break
        }
        guard fields.count == 5, fields.first == "f", let size = UInt64(fields[1]),
              let modified = Int64(fields[2]), let inode = UInt64(fields[3]), let changed = Int64(fields[4]) else {
            throw FileTransferFailure.unsupportedItem
        }
        return .init(components: [], kind: .file, version: .init(size: size,
                    modified: Date(timeIntervalSince1970: TimeInterval(modified)), inode: inode,
                    created: Date(timeIntervalSince1970: TimeInterval(changed))))
    }

    func ensureFileTransferStage(_ directory: String) async throws {
        let script = #"""
            [ ! -L "$1" ] || exit 66
            if [ ! -d "$1" ]; then (umask 077; mkdir -- "$1"); fi
            """#
        let result = try await run(script, [directory])
        if result.status == 66 { throw RemoteFileFailure.destinationExists }
        try RemoteFileFailure.check(result)
    }

    func removeFileTransferStage(_ directory: String) async throws {
        try RemoteFileFailure.check(await run(#"rm -rf -- "$1""#, [directory]))
    }

    private func compareTransferPrefix(_ local: URL, remote: String, size: UInt64) async throws -> Bool {
        let sampleLength = min(size, 32_768)
        let handle = try FileHandle(forReadingFrom: local)
        defer { try? handle.close() }
        for start in size > sampleLength ? [0, size - sampleLength] : [0] {
            try handle.seek(toOffset: start)
            let sample = try await run(#"tail -c "+$2" "$1" | head -c "$3""#,
                                       [remote, String(start + 1), String(sampleLength)])
            try RemoteFileFailure.check(sample)
            guard sample.stdout.count == sampleLength,
                  try handle.read(upToCount: Int(sampleLength)) == sample.stdout else { return false }
        }
        return true
    }

    private func publishFileTransfer(item: String, to destination: String, size: UInt64, administrator: Bool) async throws {
        let script = #"""
            unset CDPATH
            cd -P -- "${2%/*}/" || exit 1
            name=${2##*/}
            [ ! -e "./$name" ] && [ ! -L "./$name" ] || exit 66
            stage=$(mktemp -d ./.mactern-publish.XXXXXXXXXX) || exit 1
            trap 'rm -f -- "$stage/$name"; rmdir -- "$stage"' EXIT
            trap 'exit 1' HUP INT TERM
            if [ "$4" = admin ]; then
                viewer=${SUDO_UID:-}
                case $viewer in ""|*[!0-9]*) exit 1 ;; esac
                sudo -n -u "#$viewer" -- /bin/cat -- "$1" > "$stage/$name" || exit 1
            else
                ln -- "$1" "$stage/$name" || exit 1
            fi
            size=$(wc -c < "$stage/$name") || exit 1
            [ "$size" -eq "$3" ] || exit 70
            ln -- "$stage/$name" . && exit 0
            [ ! -e "./$name" ] && [ ! -L "./$name" ] || exit 66
            exit 1
            """#
        let result = try await run(script, [item, destination, String(size), administrator ? "admin" : ""], timeout: 3600)
        if result.status == 66 { throw RemoteFileFailure.destinationExists }
        if result.status == 70 { throw FileTransferFailure.sourceChanged }
        try RemoteFileFailure.check(result)
    }
}

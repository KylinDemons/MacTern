import Foundation

extension RemoteFileShell {
    func runPackedFileTransfer(_ job: FileTransferRequest, id: UUID, manifest: URL,
                               progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws {
        guard let packing = job.packing else { throw FileTransferFailure.unsupportedItem }
        let stage = packedRemoteDirectory(job, id: id)
        let archivePath = RemoteDirectory.itemPath("archive." + packing.suffix, in: stage)
        let archive = packedLocalArchive(manifest, packing: packing)
        try Task.checkCancellation()
        switch job.direction {
        case .upload:
            guard try await fileTransferMetadata(job.remote) == nil else { throw RemoteFileFailure.destinationExists }
            if try FileTransferDisk.metadata(archive) == nil {
                let root = try FileTransferDisk.metadata(job.local)
                guard root?.kind == .directory else { throw FileTransferFailure.sourceChanged }
                let name = job.local.lastPathComponent
                let staging = archive.appendingPathExtension("part")
                defer { try? FileManager.default.removeItem(at: staging) }
                let result = try await CommandRunner.run("/usr/bin/tar", arguments: [
                    "--no-mac-metadata", packing.createFlag, staging.path, "-C", job.local.deletingLastPathComponent().path,
                    "--", "./" + name
                ], timeout: 3600)
                _ = try result.checkedText()
                try Task.checkCancellation()
                try FileTransferDisk.publish(staging, to: archive)
            }
            try await ensureFileTransferStage(stage)
            if try await fileTransferMetadata(archivePath) == nil {
                let wire = packedWireJob(job, local: archive, remote: archivePath)
                try await transferPackedBytes(wire, id: id, manifest: manifest, progress: progress)
            } else {
                guard let local = try FileTransferDisk.metadata(archive),
                      try await fileTransferMetadata(archivePath)?.byteCount == local.byteCount else {
                    throw FileTransferFailure.sourceChanged
                }
                progress(.init(bytes: local.byteCount, total: local.byteCount))
            }
            try Task.checkCancellation()
            try await extractUploadedArchive(archivePath, packing: packing, stage: stage, job: job)
        case .download:
            guard try FileTransferDisk.metadata(job.local) == nil else { throw RemoteFileFailure.destinationExists }
            guard job.remote != "/", !stage.hasPrefix(job.remote + "/") else { throw RemoteArchiveFailure.insideSource }
            try await ensureFileTransferStage(stage)
            if try await fileTransferMetadata(archivePath) == nil {
                let script = Self.outsideDirectoryScript + "\n" + #"""
                    [ ! -L "$1" ] && [ -d "$1" ] || exit 70
                    is_outside_directory "$1" "${2%/*}" || exit 75
                    unset TAR_OPTIONS GZIP
                    trap 'rm -f -- "$2.part"' EXIT
                    trap 'exit 1' HUP INT TERM
                    tar "$3" "$2.part" -C "${1%/*}/" "./${1##*/}" || exit 1
                    mv -- "$2.part" "$2"
                    """#
                let result = try await run(script, [job.remote, archivePath, packing.createFlag], timeout: 3600)
                if result.status == 70 { throw FileTransferFailure.sourceChanged }
                if result.status == 75 { throw RemoteArchiveFailure.insideSource }
                try RemoteFileFailure.check(result)
            }
            let wire = packedWireJob(job, local: job.keepsArchive == true ? job.local : archive, remote: archivePath)
            if try FileTransferDisk.metadata(wire.local) == nil {
                try await transferPackedBytes(wire, id: id, manifest: manifest, progress: progress)
            }
            if job.keepsArchive != true {
                try await extractDownloadedArchive(archive, job: job, id: id, packing: packing)
            }
        }
        try? await removeFileTransferStage(stage)
        try? FileManager.default.removeItem(at: archive)
    }

    func discardPackedFileTransfer(_ job: FileTransferRequest, id: UUID, manifest: URL) async throws {
        guard let packing = job.packing else { return }
        let stagingMode = job.administrator == nil ? nil : (administrator ?? job.administrator)
        let stagingShell = RemoteFileShell(host: host, ssh: ssh, administrator: stagingMode)
        let stage = packedRemoteDirectory(job, id: id)
        let archive = packedLocalArchive(manifest, packing: packing)
        let wire = packedWireJob(job, local: job.direction == .download && job.keepsArchive == true ? job.local : archive,
                                remote: RemoteDirectory.itemPath("archive." + packing.suffix, in: stage))
        if job.usesSFTP {
            try await SFTPClient(host: host, ssh: ssh).discardTransfer(wire, id: id)
        } else {
            try await stagingShell.discardFileTransfer(wire, id: id)
        }
        try await stagingShell.removeFileTransferStage(stage)
        if job.direction == .download, try FileTransferDisk.metadata(job.localStage(id)) != nil {
            try FileManager.default.removeItem(at: job.localStage(id))
        }
        for item in [archive, archive.appendingPathExtension("part")] {
            if try FileTransferDisk.metadata(item) != nil { try FileManager.default.removeItem(at: item) }
        }
    }

    private func packedRemoteDirectory(_ job: FileTransferRequest, id: UUID) -> String {
        if job.direction == .upload { return job.remoteStage(id) }
        let name = ".mactern-packed-" + id.uuidString.lowercased()
        let parent = job.remote == "/tmp" || job.remote == "/" ? (job.remote as NSString).deletingLastPathComponent : "/tmp"
        return RemoteDirectory.itemPath(name, in: parent)
    }

    private func packedLocalArchive(_ manifest: URL, packing: FileTransferRequest.Packing) -> URL {
        manifest.deletingPathExtension().appendingPathExtension(packing.suffix)
    }

    private func packedWireJob(_ job: FileTransferRequest, local: URL, remote: String) -> FileTransferRequest {
        .init(direction: job.direction, local: local, remote: remote, isDirectory: false, usesSFTP: job.usesSFTP,
              administrator: job.administrator)
    }

    private func transferPackedBytes(_ job: FileTransferRequest, id: UUID, manifest: URL,
                                     progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws {
        if job.usesSFTP {
            try await SFTPClient(host: host, ssh: ssh).transfer(job, id: id, manifest: manifest, progress: progress)
        } else {
            try await runFileTransfer(job, id: id, manifest: manifest, progress: progress)
        }
    }

    private func extractDownloadedArchive(_ archive: URL, job: FileTransferRequest, id: UUID,
                                          packing: FileTransferRequest.Packing) async throws {
        let stage = job.localStage(id)
        try FileTransferDisk.createDirectory(stage, privateDirectory: true)
        let extraction = stage.appendingPathComponent("extracted", isDirectory: true)
        if try FileTransferDisk.metadata(extraction) != nil { try FileManager.default.removeItem(at: extraction) }
        try FileTransferDisk.createDirectory(extraction, privateDirectory: true)
        let output = try await CommandRunner.run("/usr/bin/tar", arguments: [
            "--no-same-owner", "--no-same-permissions", "--no-mac-metadata", packing.extractFlag, archive.path,
            "-C", extraction.path
        ], timeout: 3600)
        _ = try output.checkedText()
        let item = extraction.appendingPathComponent(job.name)
        guard try FileTransferDisk.metadata(item)?.kind == .directory else { throw FileTransferFailure.unsupportedItem }
        try Task.checkCancellation()
        try FileTransferDisk.publish(item, to: job.local)
        try? FileManager.default.removeItem(at: stage)
    }

    private func extractUploadedArchive(_ archive: String, packing: FileTransferRequest.Packing, stage: String,
                                        job: FileTransferRequest) async throws {
        let script = #"""
            unset TAR_OPTIONS GZIP CDPATH
            [ ! -e "$4" ] && [ ! -L "$4" ] || exit 66
            extract=$(mktemp -d "$2/extract.XXXXXXXXXX") || exit 1
            trap 'rm -rf -- "$extract"' EXIT
            trap 'exit 1' HUP INT TERM
            tar "$3" "$1" --no-same-owner --no-same-permissions -C "$extract" || exit 1
            item=$extract/$5
            [ ! -L "$item" ] && [ -d "$item" ] || exit 70
            [ ! -e "$4" ] && [ ! -L "$4" ] || exit 66
            if mv --help 2>&1 | grep -q -- '--no-target-directory'; then
                mv -nT -- "$item" "$4" || exit 1
            else
                mv -n -- "$item" "${4%/*}/" || exit 1
            fi
            [ ! -e "$item" ] || exit 66
            """#
        let result = try await run(script, [archive, stage, packing.extractFlag, job.remote, job.name], timeout: 3600)
        if result.status == 66 { throw RemoteFileFailure.destinationExists }
        if result.status == 70 { throw FileTransferFailure.unsupportedItem }
        try RemoteFileFailure.check(result)
    }
}

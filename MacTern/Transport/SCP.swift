import Foundation

struct SCPClient: RemoteFileClient {
    let host: HostProfile
    let ssh: OpenSSH

    func list(_ path: String) async throws -> RemoteDirectory {
        try await RemoteFileShell(host: host, ssh: ssh).list(path)
    }

    func resolveLink(_ link: RemoteFile) async throws -> RemoteFile {
        try await RemoteFileShell(host: host, ssh: ssh).resolveLink(link)
    }

    func create(_ kind: RemoteCreationKind, named name: String, in directory: String) async throws {
        try await RemoteFileShell(host: host, ssh: ssh).create(kind, named: name, in: directory)
    }

    func upload(_ local: URL, into directory: String) async throws {
        guard try local.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MacTernError(message: String(localized: "Select a regular file to upload."))
        }
        let name = local.lastPathComponent
        try Self.checkTransferName(name)
        let staging = RemoteDirectory.itemPath(".mactern-\(UUID().uuidString).part", in: directory)
        let stagedFile = RemoteDirectory.itemPath(name, in: staging)
        let cleanup = "rm -f \(RemoteFileShell.quote(stagedFile)); rmdir \(RemoteFileShell.quote(staging))"

        // Stage in the destination directory so linking the complete file into
        // place fails atomically if another file already has that name.
        do {
            _ = try await ssh.run("mkdir -m 700 \(RemoteFileShell.quote(staging))", on: host)
            try await transfer([local.path, "localhost:\(RemoteFileShell.quote(staging + "/"))"])
            try Task.checkCancellation()
            let destination = RemoteDirectory.itemPath("", in: directory)
            _ = try await ssh.run("ln \(RemoteFileShell.quote(stagedFile)) \(RemoteFileShell.quote(destination))", on: host)
        } catch {
            await removeStaging(with: cleanup)
            throw error
        }
        await removeStaging(with: cleanup)
    }

    func download(_ remote: RemoteFile, to local: URL) async throws {
        try Self.checkTransferName(remote.name)
        let manager = FileManager.default
        guard !manager.fileExists(atPath: local.path) else {
            throw MacTernError(message: String(localized: "A file already exists at that location. Choose a new name."))
        }
        let staging = local.deletingLastPathComponent()
            .appendingPathComponent(".mactern-\(UUID().uuidString).part", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }

        // scp compares its shell-escaped operand to the unescaped name sent on the wire.
        // Validate the single result in an empty private directory before moving it into place.
        try await transfer(["localhost:\(RemoteFileShell.quote(remote.path))", staging.path], checkReceivedName: false)
        let entries = try manager.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isRegularFileKey])
        guard entries.count == 1, let entry = entries.first, entry.lastPathComponent == remote.name,
              try entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MacTernError(message: String(localized: "The SCP server did not return the requested file."))
        }
        try Task.checkCancellation()
        try manager.moveItem(at: entry, to: local)
    }

    func replaceContents(of remote: RemoteFile, from local: URL) async throws {
        try await RemoteFileShell(host: host, ssh: ssh).replaceContents(of: remote, from: local)
    }

    private func transfer(_ operands: [String], checkReceivedName: Bool = true) async throws {
        var arguments = try ssh.scpArguments(for: host)
        if !checkReceivedName { arguments.append("-T") }
        let output = try await CommandRunner.run(host.sshClientMode.executable("scp"), arguments: arguments + ["--"] + operands,
                                                 timeout: 3600)
        _ = try output.checkedText()
    }

    private func removeStaging(with command: String) async {
        // A cancelled transfer still needs to remove its partial upload.
        _ = await Task.detached { [ssh, host] in try? await ssh.run(command, on: host) }.value
    }

    private static func checkTransferName(_ name: String) throws {
        guard !name.utf8.contains(10) else {
            throw MacTernError(message: String(localized: "SCP cannot transfer a file with a newline in its name."))
        }
    }

}

import Foundation

struct RemoteFileShell: RemoteFileClient {
    let host: HostProfile
    let ssh: OpenSSH
    var administratorPasswordID: UUID? = nil

    private static let sudoPrompt = "[MacTern sudo password]"

    func verifyAdministrator() async throws {
        let result = try await run("id -u", [], keepPrompt: true)
        guard result.status == 0, String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            throw RemoteFileFailure.sudoUnavailable
        }
        guard String(decoding: result.stderr, as: UTF8.self).contains(Self.sudoPrompt) else {
            throw RemoteFileFailure.sudoPasswordNotRequested
        }
    }

    func rename(_ file: RemoteFile, to name: String, in directory: String) async throws {
        guard Self.isValidName(name) else { throw RemoteFileFailure.invalidName }
        try await place(file, in: directory, as: name, move: true)
    }

    func paste(_ file: RemoteFile, into directory: String, move: Bool) async throws {
        try await place(file, in: directory, as: file.name, move: move)
    }

    func delete(_ file: RemoteFile) async throws {
        try RemoteFileFailure.check(await run("rm -rf -- \"$1\"", [checkedPath(file)], timeout: 3600))
    }

    func changePermissions(_ file: RemoteFile, to permissions: RemoteFilePermissions,
                           recursively: Bool = false) async throws {
        let script = #"""
            [ ! -L "$1" ] || exit 68
            if [ "$3" = recursive ]; then
                [ -d "$1" ] || exit 69
                # Process children before removing directory search permissions.
                find "$1" -depth ! -type l -exec chmod -- "$2" {} +
            else
                chmod -- "$2" "$1"
            fi
            """#
        let result = try await run(script, [checkedPath(file), permissions.chmodExpression,
                                            recursively ? "recursive" : "single"], timeout: recursively ? 3600 : 20)
        if result.status == 68 { throw RemoteFileFailure.symbolicLinkMode }
        if result.status == 69 { throw RemoteFileFailure.recursiveModeRequiresDirectory }
        try RemoteFileFailure.check(result)
    }

    func changeOwner(_ file: RemoteFile, to owner: String) async throws {
        guard Self.isValidOwner(owner) else { throw RemoteFileFailure.invalidOwner }
        let script = #"""
            case $2 in
                *[!0-9]*) uid=$(id -u "$2" 2>/dev/null) || exit 69 ;;
                *) uid=$2 ;;
            esac
            chown -h -- "$uid" "$1"
            """#
        let result = try await run(script, [checkedPath(file), owner])
        if result.status == 69 { throw RemoteFileFailure.invalidOwner }
        try RemoteFileFailure.check(result)
    }

    private func place(_ file: RemoteFile, in directory: String, as name: String, move: Bool) async throws {
        let result = try await run(Self.placeScript, [checkedPath(file), directory, name, move ? "move" : "copy"],
                                   timeout: 3600)
        if result.status == 66 { throw RemoteFileFailure.destinationExists }
        if result.status == 67 { throw RemoteFileFailure.insideSource }
        try RemoteFileFailure.check(result)
    }

    private static let placeScript = #"""
        source=$1
        unset CDPATH
        cd -P -- "$2" || exit 1
        destination=${PWD%/}/$3
        [ ! -e "$destination" ] && [ ! -L "$destination" ] || exit 66
        if [ -d "$source" ] && [ ! -L "$source" ]; then
            physical_source=$(cd -P -- "$source" && printf '%s.' "$PWD") || exit 1
            case $destination in "${physical_source%.}"/*) exit 67 ;; esac
        fi
        stage=
        trap '[ -z "$stage" ] || rm -rf -- "$stage"' EXIT
        trap 'exit 1' HUP INT TERM
        if [ "$4" = copy ]; then
            stage=$(mktemp -d "./.mactern-copy.XXXXXXXXXX") || exit 1
            cp -RP -- "$source" "$stage/item" || exit 1
            source=$stage/item
        fi
        [ ! -e "$destination" ] && [ ! -L "$destination" ] || exit 66
        if mv --help 2>&1 | grep -q -- '--no-target-directory'; then
            mv -nT -- "$source" "$destination" || exit 1
        else
            mv -n -- "$source" "$destination" || exit 1
        fi
        [ ! -e "$source" ] && [ ! -L "$source" ] || exit 66
        """#

    func upload(_ file: URL, into directory: String) async throws {
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MacTernError(message: String(localized: "Select a regular file to upload."))
        }
        guard Self.isValidName(file.lastPathComponent) else { throw RemoteFileFailure.invalidName }
        // The upload stream and sudo authentication use separate SSH channels.
        let login = Self(host: host, ssh: ssh)
        let temporary = "/tmp/.mactern-upload-\(UUID().uuidString)"
        let stagedFile = temporary + "/upload"
        let stage = #"umask 077; mkdir -- "$1" && cat > "$2""#
        do {
            try RemoteFileFailure.check(await login.run(stage, [temporary, stagedFile], timeout: 3600, input: .file(file)))
            try Task.checkCancellation()
            let result = try await run(Self.placeScript, [stagedFile, directory, file.lastPathComponent, "copy"],
                                       timeout: 3600)
            if result.status == 66 { throw RemoteFileFailure.destinationExists }
            try RemoteFileFailure.check(result)
        } catch {
            await login.removeUploadStaging(temporary, stagedFile)
            throw error
        }
        await login.removeUploadStaging(temporary, stagedFile)
    }

    func download(_ file: RemoteFile, to destination: URL) async throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else { throw RemoteFileFailure.destinationExists }
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".mactern-\(UUID().uuidString).part")
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw MacTernError(message: String(localized: "Could not create a temporary file at the destination."))
        }
        defer { try? manager.removeItem(at: temporary) }
        let script = #"""
            [ ! -L "$1" ] && [ -f "$1" ] || exit 70
            cat -- "$1"
            """#
        let output = try await run(script, [checkedPath(file)], timeout: 3600, outputFile: temporary)
        if output.status == 70 { throw RemoteFileFailure.notRegularFile }
        try RemoteFileFailure.check(output)
        try Task.checkCancellation()
        try manager.moveItem(at: temporary, to: destination)
    }

    private func removeUploadStaging(_ directory: String, _ file: String) async {
        _ = await Task.detached {
            try? await run(#"rm -f -- "$2"; rmdir -- "$1""#, [directory, file])
        }.value
    }

    private func checkedPath(_ file: RemoteFile) throws -> String {
        guard file.path.hasPrefix("/"), file.path.hasSuffix("/" + file.name), Self.isValidName(file.name) else {
            throw RemoteFileFailure.invalidName
        }
        return file.path
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.utf8.contains(47)
    }

    static func isValidOwner(_ owner: String) -> Bool {
        guard !owner.isEmpty, !owner.hasPrefix("-"), owner.utf8.count <= 255,
              owner.rangeOfCharacter(from: .controlCharacters) == nil,
              !owner.contains(":"), !owner.contains("/") else { return false }
        return !owner.utf8.allSatisfy { (48...57).contains($0) } || UInt32(owner) != nil
    }

    private func run(_ script: String, _ arguments: [String], timeout: TimeInterval = 20,
                     outputLimit: Int = 1_048_576, input: CommandRunner.Input? = nil,
                     outputFile: URL? = nil, keepPrompt: Bool = false) async throws -> CommandOutput {
        let operands = arguments.map(Self.quote).joined(separator: " ")
        let command: String
        var commandInput = input
        if let administratorPasswordID {
            let password = try await Task.detached {
                try ssh.credentials.read(id: administratorPasswordID, allowInteraction: true)
            }.value
            guard var password else { throw RemoteFileFailure.sudoPasswordMissing }
            try Task.checkCancellation()
            password.append(10)
            commandInput = .data(password)
            let elevated = Self.quote("exec </dev/null\nexport LC_ALL=C\n" + script)
            command = """
                export LC_ALL=C
                command -v sudo >/dev/null 2>&1 || exit 90
                exec sudo -k -S -p \(Self.quote(Self.sudoPrompt)) -u root -- /bin/sh -c \(elevated) sh \(operands)
                """
        } else {
            command = "/bin/sh -c \(Self.quote("export LC_ALL=C\n" + script)) sh \(operands)"
        }
        let invocation = try ssh.commandInvocation(on: host, command: command)
        let result = try await CommandRunner.run(OpenSSH.executable, arguments: invocation.arguments, timeout: timeout,
                                                 outputLimit: outputLimit, sshInvocation: invocation,
                                                 input: commandInput, outputFile: outputFile)
        guard administratorPasswordID != nil else { return result }
        if result.status == 90 { throw RemoteFileFailure.sudoMissing }
        let detail = String(decoding: result.stderr, as: UTF8.self)
        if result.status != 0 {
            if detail.contains("incorrect password") || detail.contains("Sorry, try again")
                || detail.contains("no password was provided") {
                throw RemoteFileFailure.sudoPasswordRejected
            }
            if detail.contains("sudoers") || detail.contains("not allowed to execute")
                || detail.contains("must have a tty") || detail.contains("a terminal is required") {
                throw RemoteFileFailure.sudoUnavailable
            }
        }
        if !keepPrompt, detail.contains(Self.sudoPrompt) {
            let clean = detail.replacingOccurrences(of: Self.sudoPrompt, with: "")
            return CommandOutput(stdout: result.stdout, stderr: Data(clean.utf8), status: result.status)
        }
        return result
    }

    // Use a shell channel for SCP and administrator directory listings, with
    // NUL-separated fields so whitespace in a path cannot split a record.
    private static let listScript = #"""
        unset CDPATH
        case $1 in /*) folder=$1 ;; *) folder=./$1 ;; esac
        cd -P "$folder" || exit 1
        [ -r . ] && [ -x . ] || exit 64
        export LC_ALL=C
        if stat -c '%s %Y %a %u %U' . >/dev/null 2>&1; then
            stat_option=-c format='%s %Y %a %u %U'
        elif stat -f '%z %m %Op %u %Su' . >/dev/null 2>&1; then
            stat_option=-f format='%z %m %Op %u %Su'
        else
            stat_option=
        fi
        printf '%s\000' "$PWD"
        count=0
        for entry in ./.[!.]* ./..?* ./*; do
            if [ -L "$entry" ]; then
                kind=o
            elif [ -d "$entry" ]; then
                kind=d
            elif [ -f "$entry" ]; then
                kind=f
            elif [ -e "$entry" ]; then
                kind=o
            else
                continue
            fi
            count=$((count + 1))
            [ "$count" -le 50000 ] || exit 65
            metadata=
            if [ -n "$stat_option" ]; then
                metadata=$(stat "$stat_option" "$format" "$entry" 2>/dev/null) || metadata=
            fi
            printf '%s\000%s\000%s\000' "${entry#./}" "$kind" "$metadata"
        done
        """#

    func list(_ path: String) async throws -> RemoteDirectory {
        let limit = 32 * 1024 * 1024
        let output = try await run(Self.listScript, [path], timeout: 120, outputLimit: limit)
        if output.status == 64 {
            throw RemoteFileFailure.permissionDenied(String(localized: "The remote folder cannot be read."))
        }
        if output.status == 65 || output.stdout.count >= limit {
            throw MacTernError(message: String(localized: "This folder exceeds the directory listing limit."))
        }
        try RemoteFileFailure.check(output)
        return try Self.parseListing(output.stdout)
    }

    private static func parseListing(_ data: Data) throws -> RemoteDirectory {
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count >= 2, fields.last?.isEmpty == true, (fields.count - 2).isMultiple(of: 3),
              let directory = String(data: fields[0], encoding: .utf8), directory.hasPrefix("/") else {
            throw MacTernError(message: String(localized: "The remote shell returned an invalid directory listing."))
        }

        var files: [RemoteFile] = []
        for index in stride(from: 1, to: fields.count - 1, by: 3) {
            guard let name = String(data: fields[index], encoding: .utf8), !name.isEmpty,
                  name != ".", name != "..", !name.contains("/") else { continue }
            let kind: RemoteFile.Kind
            switch fields[index + 1].first {
            case 100: kind = .directory
            case 102: kind = .file
            default: kind = .other
            }
            var metadata = fields[index + 2].split(separator: 32, maxSplits: 4).makeIterator()
            let size = metadata.next().flatMap { UInt64(String(decoding: $0, as: UTF8.self)) }
            let modified = metadata.next()
                .flatMap { Int64(String(decoding: $0, as: UTF8.self)) }
                .map { Date(timeIntervalSince1970: TimeInterval($0)) }
            let permissions = metadata.next()
                .flatMap { UInt32(String(decoding: $0, as: UTF8.self), radix: 8) }
                .map { RemoteFilePermissions(bits: $0 & 0o7777) }
            let ownerID = metadata.next().flatMap { UInt32(String(decoding: $0, as: UTF8.self)) }
            let ownerName = metadata.next().flatMap { String(data: $0, encoding: .utf8) }
            files.append(RemoteFile(name: name, path: RemoteDirectory.itemPath(name, in: directory),
                                    kind: kind, size: size, modified: modified, permissions: permissions,
                                    ownerID: ownerID, ownerName: ownerName == "UNKNOWN" ? nil : ownerName))
        }
        return RemoteDirectory(path: directory, files: files)
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

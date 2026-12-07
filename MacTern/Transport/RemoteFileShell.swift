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

    func delete(_ files: [RemoteFile], in directory: String) async throws -> (removed: Set<String>, errors: [Error]) {
        guard Self.isValidAbsoluteDirectory(directory) else { throw RemoteFileFailure.invalidName }
        guard !files.isEmpty else { return ([], []) }

        var batches: [[RemoteFile]] = [[]]
        var batchBytes = 0
        for file in files {
            let path = try checkedPath(file)
            guard path.utf8.elementsEqual(RemoteDirectory.itemPath(file.name, in: directory).utf8) else {
                throw RemoteFileFailure.invalidName
            }
            let bytes = Self.quote("./" + file.name).utf8.count + 1
            // Keep each command small enough for SSH servers and remote shells with argument limits.
            if batchBytes + bytes > 16 * 1024, !batches[batches.count - 1].isEmpty {
                batches.append([])
                batchBytes = 0
            }
            batches[batches.count - 1].append(file)
            batchBytes += bytes
        }

        var removed: Set<String> = []
        var errors: [Error] = []
        for batch in batches {
            try Task.checkCancellation()
            let result = try await run(Self.deleteScript, [directory] + batch.map { "./" + $0.name }, timeout: 3600)
            if result.status == 0 {
                removed.formUnion(batch.map(\.id))
                continue
            }
            let fields = String(decoding: result.stdout, as: UTF8.self).split(separator: "\u{0}")
            let diagnostic: CommandOutput
            if fields.first == "remaining", fields.last == "checked" {
                let indices = fields.dropFirst().dropLast().compactMap { Int($0) }
                if indices.count == fields.count - 2, indices.allSatisfy({ batch.indices.contains($0) }) {
                    let remaining = Set(indices)
                    removed.formUnion(batch.indices.lazy.filter { !remaining.contains($0) }.map { batch[$0].id })
                }
                diagnostic = CommandOutput(stdout: Data(), stderr: result.stderr, status: result.status)
            } else {
                diagnostic = result
            }
            do { try RemoteFileFailure.check(diagnostic) }
            catch {
                if result.status == 255 { throw error }
                errors.append(error)
            }
        }
        return (removed, errors)
    }

    private static let deleteScript = #"""
        unset CDPATH
        cd -P -- "$1" || exit 1
        shift
        rm -rf -- "$@" && exit 0
        status=$?
        # Check for partial completion only after a failed command, while still on the host.
        [ -x . ] || exit "$status"
        printf 'remaining\000'
        index=0
        for item do
            if [ -e "$item" ] || [ -L "$item" ]; then printf '%s\000' "$index"; fi
            index=$((index + 1))
        done
        printf 'checked\000'
        exit "$status"
        """#

    func create(_ kind: RemoteCreationKind, named name: String, in directory: String) async throws {
        guard Self.isValidName(name) else { throw RemoteFileFailure.invalidName }
        let script = #"""
            unset CDPATH
            cd -P -- "$1" || exit 1
            target=./$2
            [ ! -e "$target" ] && [ ! -L "$target" ] || exit 66
            if [ "$3" = directory ]; then
                mkdir -- "$target" && exit 0
            else
                stage=$(mktemp -d ./.mactern-create.XXXXXXXXXX) || exit 1
                entry=$stage/$2
                trap 'rm -f -- "$entry"; rmdir -- "$stage"' EXIT
                trap 'exit 1' HUP INT TERM
                : > "$entry" || exit 1
                # Linking the staged file into this directory fails if its name is already taken.
                ln -- "$entry" . && exit 0
            fi
            [ ! -e "$target" ] && [ ! -L "$target" ] || exit 66
            exit 1
            """#
        let result = try await run(script, [directory, name, kind == .directory ? "directory" : "file"])
        if result.status == 66 { throw RemoteFileFailure.destinationExists }
        try RemoteFileFailure.check(result)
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

    func listOwnershipAccounts() async throws -> RemoteAccountDirectory {
        let script = Self.ownershipAccountsScript + "\naccount_rows passwd\nprintf '\\000'\naccount_rows group"
        let limit = 8 * 1024 * 1024
        let output = try await run(script, [], outputLimit: limit)
        try RemoteFileFailure.check(output)
        let sections = output.stdout.split(separator: 0, omittingEmptySubsequences: false)
        guard output.stdout.count < limit, sections.count == 2 else {
            throw MacTernError(message: String(localized: "Could not load users and groups from the host."))
        }
        return RemoteAccountDirectory(users: Self.parseAccounts(sections[0]), groups: Self.parseAccounts(sections[1]))
    }

    func validateOwnershipNames(_ names: RemoteOwnershipNames) async throws -> RemoteOwnershipValidation {
        let script = Self.ownershipAccountsScript + #"""

            if [ -z "$1" ] || [ -n "$(account_id passwd "$1")" ]; then printf '1'; else printf '0'; fi
            if [ -z "$2" ] || [ -n "$(account_id group "$2")" ]; then printf '1'; else printf '0'; fi
            """#
        let ownerValid = names.owner.isEmpty || RemoteOwnershipNames.isValidName(names.owner)
        let groupValid = names.group.isEmpty || RemoteOwnershipNames.isValidName(names.group)
        let output = try await run(script, [ownerValid ? names.owner : "", groupValid ? names.group : ""])
        try RemoteFileFailure.check(output)
        let fields = Array(output.stdout)
        guard fields.count == 2, fields.allSatisfy({ $0 == 48 || $0 == 49 }) else {
            throw MacTernError(message: String(localized: "Could not verify the user or group on the host."))
        }
        return RemoteOwnershipValidation(userExists: ownerValid && fields[0] == 49,
                                         groupExists: groupValid && fields[1] == 49)
    }

    func changeOwnership(_ file: RemoteFile, to ownership: RemoteOwnershipChange,
                         recursively: Bool) async throws {
        let owner: String
        let group: String
        let mode: String
        switch ownership {
        case .names(let names):
            guard names.owner.isEmpty || RemoteOwnershipNames.isValidName(names.owner) else {
                throw RemoteFileFailure.userNotFound
            }
            guard names.group.isEmpty || RemoteOwnershipNames.isValidName(names.group) else {
                throw RemoteFileFailure.groupNotFound
            }
            (owner, group, mode) = (names.owner, names.group, "names")
        case .numeric(let uid, let gid):
            guard administratorPasswordID != nil else { throw RemoteFileFailure.numericOwnershipRequiresAdministrator }
            guard uid != .max, gid != .max else { throw RemoteFileFailure.invalidOwnershipID }
            (owner, group, mode) = (uid.map(String.init) ?? "", gid.map(String.init) ?? "", "numeric")
        }
        guard !owner.isEmpty || !group.isEmpty else { return }

        let script = Self.ownershipAccountsScript + #"""

            item=$1
            uid=$2
            gid=$3
            recursive=$5
            if [ "$recursive" = recursive ]; then
                [ ! -L "$item" ] && [ -d "$item" ] || exit 69
            fi
            if [ "$4" = names ]; then
                if [ -n "$uid" ]; then
                    uid=$(account_id passwd "$uid")
                    [ -n "$uid" ] || exit 71
                fi
                if [ -n "$gid" ]; then
                    gid=$(account_id group "$gid")
                    [ -n "$gid" ] || exit 72
                fi
            fi
            set -- -h
            if [ "$(uname -s)" = Darwin ]; then
                set -- "$@" -n
            elif chown --version >/dev/null 2>&1; then
                # GNU chown uses a leading + to force numeric interpretation.
                if [ -n "$uid" ]; then uid=+$uid; fi
                if [ -n "$gid" ]; then gid=+$gid; fi
            fi
            spec=$uid
            if [ -n "$gid" ]; then spec=$uid:$gid; fi
            if [ "$recursive" = recursive ]; then
                find "$item" -depth ! -type l -exec chown "$@" -- "$spec" {} +
            else
                chown "$@" -- "$spec" "$item"
            fi
            """#
        let result = try await run(script, [checkedPath(file), owner, group, mode, recursively ? "recursive" : "single"],
                                   timeout: recursively ? 3600 : 20)
        if result.status == 69 { throw RemoteFileFailure.recursiveOwnershipRequiresDirectory }
        if result.status == 71 { throw RemoteFileFailure.userNotFound }
        if result.status == 72 { throw RemoteFileFailure.groupNotFound }
        try RemoteFileFailure.check(result)
    }

    // Send only account names and IDs back to MacTern, never raw account records.
    private static let ownershipAccountsScript = #"""
        account_rows() {
            database=$1
            key=${2-}
            if command -v getent >/dev/null 2>&1; then
                if [ -n "$key" ]; then getent "$database" "$key"; else getent "$database"; fi |
                    awk -F: '$3 ~ /^[0-9]+$/ { print $1 "\t" $3 }'
            elif command -v dscacheutil >/dev/null 2>&1; then
                case $database in passwd) kind=user field=uid ;; group) kind=group field=gid ;; esac
                if [ -n "$key" ]; then
                    dscacheutil -q "$kind" -a name "$key"
                else
                    dscacheutil -q "$kind"
                fi | awk -v field="$field:" '
                    /^name: / { name = substr($0, 7) }
                    $1 == field && $2 ~ /^-?[0-9]+$/ && name != "" {
                        number = $2 + 0
                        if (number < 0) number += 4294967296
                        printf "%s\t%.0f\n", name, number
                        name = ""
                    }'
            else
                ACCOUNT_KEY=$key awk -F: '
                    $3 ~ /^[0-9]+$/ && (ENVIRON["ACCOUNT_KEY"] == "" || "name:" $1 == "name:" ENVIRON["ACCOUNT_KEY"]) {
                        print $1 "\t" $3
                    }' "/etc/$database"
            fi
        }
        account_id() {
            # getent treats a decimal key as an ID, so look up a decimal username by exact name.
            case $2 in
                *[!0-9]*) account_rows "$1" "$2" ;;
                *) account_rows "$1" ;;
            esac | ACCOUNT_KEY=$2 awk -F '\t' '
                (ENVIRON["ACCOUNT_KEY"] !~ /^[0-9]+$/ || "name:" $1 == "name:" ENVIRON["ACCOUNT_KEY"]) &&
                    $2 ~ /^[0-9]+$/ && $2 + 0 < 4294967295 { print $2; exit }'
        }
        """#

    private static func parseAccounts(_ data: Data) -> [RemoteAccount] {
        var seen: Set<String> = []
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> RemoteAccount? in
            let fields = line.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2, let number = RemoteOwnershipChange.numericID(String(fields[1])) else { return nil }
            let name = String(fields[0])
            guard RemoteOwnershipNames.isValidName(name), seen.insert(name).inserted else { return nil }
            return RemoteAccount(name: name, number: number)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func place(_ file: RemoteFile, in directory: String, as name: String, move: Bool) async throws {
        let result = try await run(Self.placeScript, [checkedPath(file), directory, name, move ? "move" : "copy"],
                                   timeout: 3600)
        if result.status == 66 { throw RemoteFileFailure.destinationExists }
        if result.status == 67 { throw RemoteFileFailure.insideSource }
        try RemoteFileFailure.check(result)
    }

    static let outsideDirectoryScript = #"""
        is_outside_directory() (
            ancestor=$2
            while :; do
                [ ! "$1" -ef "$ancestor" ] || return 1
                [ "$ancestor" != / ] || return 0
                ancestor=${ancestor%/*}
                ancestor=${ancestor:-/}
            done
        )
        """#

    static let placeScript = outsideDirectoryScript + "\n" + #"""
        source=$1
        unset CDPATH
        cd -P -- "$2" || exit 1
        destination=${PWD%/}/$3
        [ ! -e "$destination" ] && [ ! -L "$destination" ] || exit 66
        if [ -d "$source" ] && [ ! -L "$source" ]; then
            is_outside_directory "$source" "$PWD" || exit 67
        fi
        if [ -n "${MACTERN_FILE_JOB:-}" ]; then task_measure "$source"; fi
        stage=
        trap '[ -z "$stage" ] || rm -rf -- "$stage"' EXIT
        trap 'exit 1' HUP INT TERM
        if [ "$4" = copy ]; then
            stage=$(mktemp -d "./.mactern-copy.XXXXXXXXXX") || exit 1
            if [ -n "${MACTERN_FILE_JOB:-}" ]; then task_watch "${PWD%/}/$stage/$3"; fi
            cp -RP -- "$source" "$stage/$3" || exit 1
            source=$stage/$3
        fi
        [ ! -e "$destination" ] && [ ! -L "$destination" ] || exit 66
        if [ "$4" = move ] && [ -n "${MACTERN_FILE_JOB:-}" ]; then task_watch "$destination"; fi
        if [ "${source##*/}" = "$3" ]; then
            mv -n -- "$source" . || exit 1
        elif mv --help 2>&1 | grep -q -- '--no-target-directory'; then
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
        try await withUploadStaging(.file(file)) { stagedFile in
            let result = try await run(Self.placeScript, [stagedFile, directory, file.lastPathComponent, "copy"],
                                       timeout: 3600)
            if result.status == 66 { throw RemoteFileFailure.destinationExists }
            try RemoteFileFailure.check(result)
        }
    }

    func withUploadStaging(_ input: CommandRunner.Input, use: (String) async throws -> Void) async throws {
        // The upload stream and sudo authentication use separate SSH channels.
        let login = Self(host: host, ssh: ssh)
        let temporary = "/tmp/.mactern-upload-\(UUID().uuidString)"
        let stagedFile = temporary + "/upload"
        let stage = #"umask 077; mkdir -- "$1" && cat > "$2""#
        do {
            try RemoteFileFailure.check(await login.run(stage, [temporary, stagedFile], timeout: 3600, input: input))
            try Task.checkCancellation()
            try await use(stagedFile)
        } catch {
            await login.removeUploadStaging(temporary, stagedFile)
            throw error
        }
        await login.removeUploadStaging(temporary, stagedFile)
    }

    func replaceContents(of file: RemoteFile, from local: URL) async throws {
        let path = try checkedPath(file)
        let attributes = try FileManager.default.attributesOfItem(atPath: local.path)
        guard let size = (attributes[.size] as? NSNumber)?.uint64Value else {
            throw CocoaError(.fileReadUnknown)
        }
        func replace(using stagedFile: String, input: CommandRunner.Input?) async throws {
            let result = try await run(Self.replaceScript, [path, String(size), stagedFile],
                                       timeout: 120, input: input)
            if result.status == 70 { throw RemoteFileFailure.notRegularFile }
            if result.status == 71 {
                throw MacTernError(message: String(localized: "The upload was incomplete. The remote file was left intact."))
            }
            try RemoteFileFailure.check(result)
        }

        if administratorPasswordID == nil {
            try await replace(using: "", input: .file(local))
        } else {
            try await withUploadStaging(.file(local)) { try await replace(using: $0, input: nil) }
        }
    }

    private static let replaceScript = #"""
        target=$1
        [ ! -L "$target" ] && [ -f "$target" ] || exit 70
        [ -w "$target" ] || { printf '%s\n' 'Permission denied' >&2; exit 1; }
        umask 077
        staging=$(mktemp -d "${target%/*}/.mactern-XXXXXXXX") || exit 1
        trap 'rm -f -- "$staging/contents"; rmdir -- "$staging"' EXIT
        trap 'exit 1' HUP INT TERM
        cp -p -- "$target" "$staging/contents" || exit 1
        if [ -n "$3" ]; then
            cat -- "$3" > "$staging/contents" || exit 1
        else
            cat > "$staging/contents" || exit 1
        fi
        size=$(wc -c < "$staging/contents") || exit 1
        [ "$size" -eq "$2" ] || exit 71
        # Writing clears set-ID bits on some systems. Restore the original mode.
        if mode=$(stat -c '%a' "$target" 2>/dev/null) || mode=$(stat -f '%Lp' "$target" 2>/dev/null); then
            chmod -- "$mode" "$staging/contents" || exit 1
        fi
        [ ! -L "$target" ] && [ -f "$target" ] || exit 70
        if [ "$(uname -s)" = Linux ]; then
            mv -fT -- "$staging/contents" "$target"
        else
            mv -f -- "$staging/contents" "$target"
        fi
        """#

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

    func checkedPath(_ file: RemoteFile) throws -> String {
        guard file.path.hasPrefix("/"), file.path.hasSuffix("/" + file.name), Self.isValidName(file.name) else {
            throw RemoteFileFailure.invalidName
        }
        return file.path
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.utf8.contains(47)
    }

    static func isValidAbsoluteDirectory(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) && path.utf8.count <= 4096
    }

    func run(_ script: String, _ arguments: [String], timeout: TimeInterval = 20,
                     outputLimit: Int = 1_048_576, input: CommandRunner.Input? = nil,
                     outputFile: URL? = nil, outputOffset: UInt64 = 0, keepPrompt: Bool = false) async throws -> CommandOutput {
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
        let result = try await CommandRunner.run(invocation.executable, arguments: invocation.arguments, timeout: timeout,
                                                 outputLimit: outputLimit, sshInvocation: invocation,
                                                 input: commandInput, outputFile: outputFile, outputOffset: outputOffset)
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

    func resolveLink(_ link: RemoteFile) async throws -> RemoteFile {
        let script = #"""
            resolve() {
                if command -v realpath >/dev/null 2>&1; then
                    realpath "$1"
                else
                    readlink -f "$1"
                fi
            }
            [ -L "$1" ] || exit 68
            target=$(resolve "$1" && printf '.') || exit 68
            # Keep trailing newlines in the path by stripping only the utility's newline.
            target=${target%'
            .'}
            [ -e "$target" ] && [ ! -L "$target" ] || exit 68
            size=
            if [ -d "$target" ]; then
                kind=d
            elif [ -f "$target" ]; then
                kind=f
                size=$(stat -c %s "$target" 2>/dev/null || stat -f %z "$target" 2>/dev/null) || size=
            else
                kind=o
            fi
            printf '%s\000%s\000%s\000' "$target" "$kind" "$size"
            """#
        let output = try await run(script, [checkedPath(link)])
        if output.status == 68 {
            let detail = String(decoding: output.stderr, as: UTF8.self)
            let error = MacTernError(message: detail)
            if RemoteFileFailure.isPermissionDenied(error) { throw RemoteFileFailure.permissionDenied(detail) }
            throw RemoteFileFailure.symbolicLinkTargetUnavailable
        }
        try RemoteFileFailure.check(output)
        let fields = output.stdout.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count == 4, fields[3].isEmpty,
              let path = String(data: fields[0], encoding: .utf8), path.hasPrefix("/") else {
            throw RemoteFileFailure.symbolicLinkTargetUnavailable
        }
        let kind: RemoteFile.Kind
        switch fields[1].first {
        case 100: kind = .directory
        case 102: kind = .file
        default: kind = .other
        }
        return RemoteFile(name: path.split(separator: "/").last.map(String.init) ?? path,
                          path: path, kind: kind, size: UInt64(String(decoding: fields[2], as: UTF8.self)),
                          modified: nil, permissions: nil, ownerID: nil, groupID: nil)
    }

    // Use a shell channel for SCP and administrator directory listings, with
    // NUL-separated fields so whitespace in a path cannot split a record.
    private static let listScript = #"""
        unset CDPATH
        case $1 in /*) folder=$1 ;; *) folder=./$1 ;; esac
        cd -P "$folder" || exit 1
        [ -r . ] && [ -x . ] || exit 64
        export LC_ALL=C
        if stat -c '%s %Y %a %u %g %U' . >/dev/null 2>&1; then
            stat_option=-c format='%s %Y %a %u %g %U'
        elif stat -f '%z %m %Op %u %g %Su' . >/dev/null 2>&1; then
            stat_option=-f format='%z %m %Op %u %g %Su'
        else
            stat_option=
        fi
        printf '%s\000' "$PWD"
        count=0
        for entry in ./.[!.]* ./..?* ./*; do
            if [ -L "$entry" ]; then
                kind=l
                if [ -d "$entry" ]; then
                    kind=ld
                elif [ -f "$entry" ]; then
                    kind=lf
                fi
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
            let linkTargetKind: RemoteFile.LinkTargetKind?
            switch String(decoding: fields[index + 1], as: UTF8.self) {
            case "d": (kind, linkTargetKind) = (.directory, nil)
            case "f": (kind, linkTargetKind) = (.file, nil)
            case "ld": (kind, linkTargetKind) = (.symbolicLink, .directory)
            case "lf": (kind, linkTargetKind) = (.symbolicLink, .file)
            case "l": (kind, linkTargetKind) = (.symbolicLink, nil)
            default: (kind, linkTargetKind) = (.other, nil)
            }
            var metadata = fields[index + 2].split(separator: 32, maxSplits: 5).makeIterator()
            let size = metadata.next().flatMap { UInt64(String(decoding: $0, as: UTF8.self)) }
            let modified = metadata.next()
                .flatMap { Int64(String(decoding: $0, as: UTF8.self)) }
                .map { Date(timeIntervalSince1970: TimeInterval($0)) }
            let permissions = metadata.next()
                .flatMap { UInt32(String(decoding: $0, as: UTF8.self), radix: 8) }
                .map { RemoteFilePermissions(bits: $0 & 0o7777) }
            let ownerID = metadata.next().flatMap { UInt32(String(decoding: $0, as: UTF8.self)) }
            let groupID = metadata.next().flatMap { UInt32(String(decoding: $0, as: UTF8.self)) }
            let ownerName = metadata.next().flatMap { String(data: $0, encoding: .utf8) }
            files.append(RemoteFile(name: name, path: RemoteDirectory.itemPath(name, in: directory),
                                    kind: kind, size: size, modified: modified, permissions: permissions,
                                    ownerID: ownerID, groupID: groupID, ownerName: ownerName == "UNKNOWN" ? nil : ownerName,
                                    linkTargetKind: linkTargetKind))
        }
        return RemoteDirectory(path: directory, files: files)
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

import CryptoKit
import Foundation

enum RemoteFileTaskKind: String, Codable {
    case copy, move, compress, extract, upload, download

    var title: String {
        switch self {
        case .copy: String(localized: "Copy")
        case .move: String(localized: "Move")
        case .compress: String(localized: "Compress")
        case .extract: String(localized: "Extract")
        case .upload: String(localized: "Upload")
        case .download: String(localized: "Download")
        }
    }
}

struct RemoteFileTaskPlan {
    struct Step {
        let label: String
        let arguments: [String]
    }

    let kind: RemoteFileTaskKind
    let name: String
    let operation: String
    let steps: [Step]
    var archiveSelection: String?
    var stopsOnConflict = false

    static func summary(for files: [RemoteFile]) -> String {
        if files.count == 1, let file = files.first { return file.name }
        return String(localized: "\(files.count) items")
    }

    fileprivate var program: Data {
        let quote = RemoteFileShell.quote
        var script = RemoteFileShell.taskWorker
        script += "\ntask_operation() (\n" + operation + "\n)\n"
        script += "\ntask_failure_text() {\n    case $1 in\n"
        let messages: [(Int, Error)] = [
            (66, RemoteFileFailure.destinationExists), (67, RemoteFileFailure.insideSource),
            (74, RemoteArchiveFailure.unsupportedEntries), (75, RemoteArchiveFailure.insideSource),
            (76, RemoteArchiveFailure.sourceChanged)
        ]
        for (status, error) in messages {
            script += "        \(status)) printf '%s\\n' \(quote(error.localizedDescription)) ;;\n"
        }
        let missingTool = String(localized: "A command required for this archive is missing.")
        script += "        73) printf '%s ' \(quote(missingTool)); task_error_output \"$1\" ;;\n"
        script += "        *) task_error_output \"$1\" ;;\n    esac\n}\n"
        script += "\nkind=\(kind.rawValue)\ntotal=\(steps.count)\n"
        script += "interrupted=\(quote(String(localized: "The remote task ended before all items were processed.")))\n"
        script += "stop_on_conflict=\(stopsOnConflict ? 1 : 0)\ntask_start\n"
        if let archiveSelection {
            // The selection is data for the archiver, even when names contain quotes or newlines.
            script += "printf '%s' \(quote(archiveSelection)) > \"$job/selection\" || exit 1\n"
        }
        for step in steps {
            script += "task_step " + ([step.label] + step.arguments).map(quote).joined(separator: " ")
            if archiveSelection != nil { script += " \"$job/selection\"" }
            script += "\n"
        }
        script += "exit 0\n"
        return Data(script.utf8)
    }
}

enum RemoteFileTaskSnapshot {
    case missing
    case preparing
    case working(processed: Int, percentOfItem: Int?)
    case finished(succeeded: Int, detail: String, successfulItems: Set<Int>)
}

struct RemoteFileTaskRejected: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension RemoteFileShell {
    static func validateTaskDirectory(_ path: String) throws {
        guard isValidAbsoluteDirectory(path) else {
            throw MacTernError(message: String(localized: "Enter a valid remote folder path."))
        }
    }

    func transferTask(_ files: [RemoteFile], into directory: String, move: Bool) throws -> RemoteFileTaskPlan {
        try Self.validateTaskDirectory(directory)
        let steps = try files.map { file in
            RemoteFileTaskPlan.Step(label: file.name, arguments: [
                try checkedPath(file), directory, file.name, move ? "move" : "copy"
            ])
        }
        return RemoteFileTaskPlan(kind: move ? .move : .copy, name: RemoteFileTaskPlan.summary(for: files),
                                  operation: Self.placeScript, steps: steps)
    }

    func startFileTask(_ plan: RemoteFileTaskPlan, id: UUID) async throws {
        let program = plan.program
        let digest = SHA256.hash(data: program).map { String(format: "%02x", $0) }.joined()
        func submit(staged: String = "", input: CommandRunner.Input? = nil) async throws {
            let result = try await run(Self.taskLauncher, [Self.taskPath(id), digest, staged], timeout: 30, input: input)
            // A lost SSH channel can mean that the server already accepted the job.
            if result.status != 0, result.status != 255 {
                do { _ = try result.checkedText() }
                catch { throw RemoteFileTaskRejected(message: error.localizedDescription) }
            }
            _ = try result.checkedText()
        }
        if administratorPasswordID != nil {
            try await withUploadStaging(.data(program)) { try await submit(staged: $0) }
        } else {
            try await submit(input: .data(program))
        }
    }

    func fileTaskStatus(_ id: UUID) async throws -> RemoteFileTaskSnapshot {
        let result = try await run(Self.taskStatus, [Self.taskPath(id)], timeout: 8)
        let parts = try result.checkedText().split(separator: "\u{0}", maxSplits: 2, omittingEmptySubsequences: false)
        let header = parts.first?.split(whereSeparator: \.isWhitespace) ?? []
        switch header.first {
        case "missing": return .missing
        case "starting": return .preparing
        case "running":
            guard header.count >= 2, let processed = Int(header[1]), processed >= 0, processed < Int.max else { break }
            let estimate = header.count >= 4 && Int(header[2]) == processed + 1 ? Int(header[3]) : nil
            return .working(processed: processed, percentOfItem: estimate)
        case "finished":
            guard header.count >= 3, let succeeded = Int(header[2]), parts.count == 3 else { break }
            let items = Set(parts[1].split(whereSeparator: \.isWhitespace).compactMap { Int($0) })
            let detail = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            return .finished(succeeded: succeeded, detail: detail, successfulItems: items)
        default: break
        }
        throw MacTernError(message: String(localized: "Could not read the remote file task status."))
    }

    func removeFinishedFileTask(_ id: UUID) async {
        // The worker hands the directory to the login user only after publishing its result.
        _ = try? await run(#"""
            [ -d "$1" ] && [ ! -L "$1" ] && [ -w "$1" ] || exit 0
            read -r phase rest < "$1/state" || exit 0
            [ "$phase" = finished ] && rm -rf -- "$1"
            """#, [Self.taskPath(id)], timeout: 8)
    }

    private static func taskPath(_ id: UUID) -> String { "/tmp/.mactern-file-task." + id.uuidString.lowercased() }

    private static let taskLauncher = #"""
        job=$1
        expected=$2
        staged=$3
        viewer=
        work_mask=$(umask)
        umask 077
        command -v nohup >/dev/null 2>&1 || exit 1
        trap '' HUP
        mkdir -- "$job" || exit 1
        trap 'rm -rf -- "$job"' EXIT
        trap 'exit 1' INT TERM
        if [ -n "$staged" ]; then
            viewer=${SUDO_UID:-}
            case $viewer in ""|*[!0-9]*) exit 1 ;; esac
            # Open the login-owned upload as that same user, then verify the private copy.
            sudo -n -u "#$viewer" -- /bin/cat -- "$staged" > "$job/work" || exit 1
        else
            cat > "$job/work" || exit 1
        fi
        if command -v sha256sum >/dev/null 2>&1; then
            actual=$(sha256sum < "$job/work") || exit 1
        elif command -v shasum >/dev/null 2>&1; then
            actual=$(shasum -a 256 < "$job/work") || exit 1
        else
            printf '%s\n' 'The remote host needs sha256sum or shasum to verify the task.' >&2
            exit 1
        fi
        [ "${actual%% *}" = "$expected" ] || exit 1
        printf 'starting\n' > "$job/state" || exit 1
        if [ -n "$viewer" ]; then
            chown -- "$viewer" "$job/state" && chmod 711 -- "$job" || exit 1
        fi
        if command -v setsid >/dev/null 2>&1; then
            nohup setsid /bin/sh "$job/work" "$job" "$viewer" "$work_mask" </dev/null >/dev/null 2>&1 &
        else
            nohup /bin/sh "$job/work" "$job" "$viewer" "$work_mask" </dev/null >/dev/null 2>&1 &
        fi
        trap - EXIT INT TERM
        """#

    private static let taskStatus = #"""
        job=$1
        if [ ! -d "$job" ] || [ -L "$job" ]; then printf 'missing\n'; exit 0; fi
        if ! read -r phase processed succeeded < "$job/state"; then printf 'starting\n'; exit 0; fi
        case $phase in
            finished)
                if [ ! -w "$job" ]; then printf 'running %s\n' "$processed"; exit 0; fi
                printf '%s %s %s\000' "$phase" "$processed" "$succeeded"
                cat -- "$job/successes" 2>/dev/null
                printf '\000'
                cat -- "$job/detail" 2>/dev/null
                ;;
            running)
                sample=$(cat -- "$job/sample" 2>/dev/null) || sample=
                printf '%s %s %s\n' "$phase" "$processed" "$sample"
                ;;
            *) printf 'starting\n' ;;
        esac
        exit 0
        """#

    fileprivate static let taskWorker = #"""
        job=$1
        viewer=$2
        work_mask=$3
        MACTERN_FILE_JOB=$job
        umask 077
        processed=0
        succeeded=0
        failed=0
        monitor=
        worker=

        task_expose() {
            if [ -n "$viewer" ]; then chown -h -- "$viewer" "$1" || return 1; fi
        }
        task_state() {
            printf '%s %s %s\n' "$1" "$processed" "$succeeded" > "$job/state.new" &&
                task_expose "$job/state.new" && mv -f -- "$job/state.new" "$job/state"
        }
        task_finish() {
            trap - EXIT INT TERM
            if [ -n "$worker" ]; then wait "$worker" 2>/dev/null; fi
            if [ -n "$monitor" ]; then
                : > "$job/stop"
                wait "$monitor" 2>/dev/null
            fi
            if [ "$processed" -lt "$total" ] && [ "$failed" -eq 0 ]; then
                printf '%s\n' "$interrupted" >> "$job/detail"
            fi
            task_expose "$job/successes"
            task_expose "$job/detail"
            rm -f -- "$job/work" "$job/selection" "$job/current" "$job/current.new" "$job/sample" \
                "$job/sample.new" "$job/budget" "$job/budget.new" "$job/target" "$job/target.new" \
                "$job/stdout" "$job/stderr" "$job/stop"
            task_state finished
            if [ -n "$viewer" ]; then
                # Hand off only after privileged work and private staging have finished.
                chmod 700 -- "$job" && chown -- "$viewer" "$job"
            fi
        }
        task_start() {
            : > "$job/successes" && : > "$job/detail" || exit 1
            trap task_finish EXIT
            trap 'exit 1' INT TERM
            task_state running || exit 1
            task_monitor &
            monitor=$!
        }

        task_bytes() {
            if [ -f "$1" ] && [ ! -L "$1" ]; then
                stat -c %s -- "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null
            elif [ -d "$1" ] && [ ! -L "$1" ]; then
                du -sk -- "$1" 2>/dev/null | awk 'NR == 1 { printf "%.0f", $1 * 1024 }'
            fi
        }
        task_budget() {
            printf '%s\n' "$1" > "$job/budget.new" && mv -f -- "$job/budget.new" "$job/budget"
        }
        task_measure() {
            task_budget "$(task_bytes "$1")"
        }
        task_watch() {
            printf '%s' "$1" > "$job/target.new" && mv -f -- "$job/target.new" "$job/target"
        }
        task_process_reads() (
            pid=$1
            if IFS= read -r command 2>/dev/null < "/proc/$pid/comm"; then
                case $command in
                    zip|unzip|tar|bsdtar|gzip|bzip2|xz)
                        awk '$1 == "rchar:" {print $2; exit}' "/proc/$pid/io" 2>/dev/null ;;
                esac
            fi
            children=
            if [ -r "/proc/$pid/task/$pid/children" ]; then
                IFS= read -r children 2>/dev/null < "/proc/$pid/task/$pid/children" || :
                for child in $children; do task_process_reads "$child"; done
            fi
        )
        task_monitor() {
            while [ ! -e "$job/stop" ]; do
                if [ -f "$job/current" ] && read -r pid step 2>/dev/null < "$job/current" &&
                   [ -f "$job/budget" ] && read -r budget 2>/dev/null < "$job/budget"; then
                    bytes=
                    case $kind in
                        copy|move)
                            if [ -f "$job/target" ]; then
                                target=$(cat -- "$job/target" 2>/dev/null; printf .)
                                bytes=$(task_bytes "${target%.}")
                            fi ;;
                        *)
                            if [ -d /proc ]; then
                                bytes=$(task_process_reads "$pid" | awk '$1 > max { max = $1 } END { if (max > 0) print max }')
                            fi ;;
                    esac
                    if [ -n "$bytes" ] && [ -n "$budget" ]; then
                        percent=$(awk -v bytes="$bytes" -v budget="$budget" 'BEGIN {
                            if (budget > 0 && bytes > 0) {
                                done = bytes * 100 / budget
                                printf "%d", (done < 95 ? done : 95)
                            }
                        }')
                        if [ -n "$percent" ]; then
                            printf '%s %s\n' "$step" "$percent" > "$job/sample.new" &&
                                task_expose "$job/sample.new" && mv -f -- "$job/sample.new" "$job/sample"
                        fi
                    fi
                fi
                sleep 2
            done
        }
        task_error_output() {
            if [ -s "$job/stderr" ]; then
                tail -c 700 -- "$job/stderr"
            elif [ -s "$job/stdout" ]; then
                tail -c 700 -- "$job/stdout"
            else
                printf '(%s)' "$1"
            fi
            printf '\n'
        }
        task_step() {
            label=$1
            shift
            rm -f -- "$job/budget" "$job/target"
            (umask "$work_mask"; task_operation "$@") > "$job/stdout" 2> "$job/stderr" &
            worker=$!
            printf '%s %s\n' "$worker" "$((processed + 1))" > "$job/current.new" &&
                mv -f -- "$job/current.new" "$job/current"
            wait "$worker"
            status=$?
            worker=
            rm -f -- "$job/current"
            processed=$((processed + 1))
            if [ "$status" -eq 0 ]; then
                succeeded=$((succeeded + 1))
                printf '%s\n' "$processed" >> "$job/successes"
            else
                failed=$((failed + 1))
                if [ "$failed" -le 5 ]; then
                    { printf '%s — ' "$label"; task_failure_text "$status"; } >> "$job/detail"
                fi
            fi
            task_state running
            if [ "$stop_on_conflict" -eq 1 ] && [ "$status" -eq 66 ]; then exit 0; fi
        }
        """#
}

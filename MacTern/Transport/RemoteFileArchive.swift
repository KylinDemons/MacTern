import Foundation

enum RemoteZIPLevel: String, CaseIterable {
    case store = "0", fast = "1", normal = "6", maximum = "9"
}

enum RemoteTARCompression: String, CaseIterable {
    case none, gzip, bzip2, xz

    var fileExtension: String {
        switch self {
        case .none: "tar"
        case .gzip: "tar.gz"
        case .bzip2: "tar.bz2"
        case .xz: "tar.xz"
        }
    }
}

enum RemoteArchiveEncoding {
    case zip(RemoteZIPLevel)
    case tar(RemoteTARCompression)

    var fileExtension: String {
        switch self {
        case .zip: "zip"
        case .tar(let compression): compression.fileExtension
        }
    }
}

struct RemoteArchive {
    enum Contents: String {
        case zip, tar, libarchive, gzip, bzip2, xz

        var isSingleFile: Bool {
            self == .gzip || self == .bzip2 || self == .xz
        }
    }

    let contents: Contents
    let baseName: String

    init?(file: RemoteFile) {
        guard file.kind == .file else { return nil }
        let formats: [(String, Contents)] = [
            (".tar.gz", .tar), (".tar.bz2", .tar), (".tar.xz", .tar),
            (".tgz", .tar), (".tbz2", .tar), (".tbz", .tar), (".txz", .tar), (".tar", .tar),
            (".zip", .zip), (".7z", .libarchive), (".rar", .libarchive),
            (".gz", .gzip), (".bz2", .bzip2), (".xz", .xz)
        ]
        let name = file.name.lowercased()
        guard let (suffix, contents) = formats.first(where: { name.hasSuffix($0.0) }) else { return nil }
        self.contents = contents
        let stem = String(file.name.dropLast(suffix.count))
        baseName = RemoteFileShell.isValidName(stem) ? stem : file.name + "-extracted"
    }
}

enum RemoteArchiveConflict: String, CaseIterable {
    case keepBoth, stop
}

enum RemoteArchiveFailure: LocalizedError {
    case missingTool(String)
    case unsupportedEntries
    case insideSource
    case sourceChanged

    var errorDescription: String? {
        switch self {
        case .missingTool(let tool):
            String(localized: "The remote host needs the “\(tool)” command for this archive.")
        case .unsupportedEntries:
            String(localized: "The archive contains unsupported file types.")
        case .insideSource:
            String(localized: "Choose a destination outside the folder being compressed.")
        case .sourceChanged:
            String(localized: "The remote item changed. Refresh the folder and try again.")
        }
    }
}

extension RemoteFileShell {
    func compressionTask(_ files: [RemoteFile], encoding: RemoteArchiveEncoding, named name: String,
                         in directory: String) throws -> RemoteFileTaskPlan {
        try Self.validateTaskDirectory(directory)
        let output = name + "." + encoding.fileExtension
        guard Self.isValidName(name), output.utf8.count <= 255, let first = files.first else {
            throw RemoteFileFailure.invalidName
        }
        let sourceBytes = first.path.utf8.dropLast(first.name.utf8.count)
        guard sourceBytes.last == 47 else { throw RemoteFileFailure.invalidName }
        let source = String(decoding: sourceBytes, as: UTF8.self)
        var selection = ""
        for file in files {
            guard try checkedPath(file) == RemoteDirectory.itemPath(file.name, in: source) else {
                throw RemoteFileFailure.invalidName
            }
            let kind: String
            switch file.kind {
            case .file: kind = "f"
            case .directory: kind = "d"
            case .symbolicLink: kind = "l"
            case .other: throw RemoteArchiveFailure.unsupportedEntries
            }
            let name = file.name.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\n", with: "\\0012")
            selection += kind + name + "\n"
        }
        let format: String
        let option: String
        switch encoding {
        case .zip(let level): (format, option) = ("zip", level.rawValue)
        case .tar(let compression): (format, option) = ("tar", compression.rawValue)
        }
        return RemoteFileTaskPlan(kind: .compress, name: output, operation: Self.archiveScript + "\n" + Self.compressScript,
                                  steps: [.init(label: output, arguments: [source, directory, output, format, option])],
                                  archiveSelection: selection)
    }

    func extractionTask(_ files: [RemoteFile], in directory: String, folder: (RemoteArchive) -> String?,
                        conflict: RemoteArchiveConflict, preservesDates: Bool) throws -> RemoteFileTaskPlan {
        try Self.validateTaskDirectory(directory)
        let steps = try files.map { file in
            guard let archive = RemoteArchive(file: file) else { throw RemoteFileFailure.notRegularFile }
            let name = folder(archive)
            if let name, !Self.isValidName(name) || name.utf8.count > 255 { throw RemoteFileFailure.invalidName }
            return RemoteFileTaskPlan.Step(label: file.name, arguments: [
                try checkedPath(file), directory, archive.contents.rawValue, archive.baseName, name ?? "",
                conflict.rawValue, preservesDates ? "preserve" : "current"
            ])
        }
        return RemoteFileTaskPlan(kind: .extract, name: RemoteFileTaskPlan.summary(for: files),
                                  operation: Self.archiveScript + "\n" + Self.extractScript, steps: steps,
                                  stopsOnConflict: conflict == .stop)
    }

    private static let archiveScript = #"""
        unset CDPATH ZIPOPT UNZIP UNZIPOPT TAR_OPTIONS GZIP BZIP BZIP2 XZ_OPT XZ_DEFAULTS
        export COPYFILE_DISABLE=1
        # Archive utilities need a UTF-8 locale for names in ZIP headers.
        for charset_locale in C.UTF-8 en_US.UTF-8; do
            if [ "$(LC_ALL=$charset_locale locale charmap 2>/dev/null)" = UTF-8 ]; then
                export LC_ALL=$charset_locale
                break
            fi
        done
        source=$1
        cd -P -- "$2" || exit 1
        exists() { [ -e "$1" ] || [ -L "$1" ]; }
        need() {
            command -v "$1" >/dev/null 2>&1 && return
            printf '%s' "$1"
            exit 73
        }
        bsd=
        if command -v bsdtar >/dev/null 2>&1; then
            bsd=bsdtar
        elif tar --version 2>/dev/null | grep -q bsdtar; then
            bsd=tar
        fi
        start_stage() {
            stage=$(mktemp -d ./.mactern-archive.XXXXXXXXXX) || exit 1
            trap 'find "$stage" -type d -exec chmod u+rwx {} \; 2>/dev/null; rm -rf -- "$stage"' EXIT
            trap 'exit 1' HUP INT TERM
        }
        """#

    private static let compressScript = outsideDirectoryScript + "\n" + #"""
        output=$3
        format=$4
        option=$5
        destination=$PWD
        ! exists "./$output" || exit 66
        if [ "$format" != zip ] || [ -z "$bsd" ]; then need "$format"; fi
        start_stage
        staged=${PWD%/}/$stage
        if [ -n "$6" ]; then
            cat -- "$6" > "$staged/selection" || exit 1
        else
            cat > "$staged/selection" || exit 1
        fi
        names=$staged/names
        archiver=${bsd:-tar}
        tar_lists=yes
        if [ "$format" = tar ] && [ -z "$bsd" ] && ! tar --help 2>&1 | grep -q -- '--null'; then
            tar_lists=no
        fi

        (
            cd -P -- "$source" || exit 1
            set --
            # Read the escaped selection without evaluating it as shell code.
            while IFS= read -r entry; do
                escaped=${entry#?}
                name=$escaped
                case $escaped in
                    *\\*) decoded=$(printf '%b.' "$escaped"); name=${decoded%.} ;;
                esac
                case $name in ""|.|..|*/*) exit 76 ;; esac
                item=./$name
                case ${entry%"$escaped"} in
                    d) [ ! -L "$item" ] && [ -d "$item" ] || exit 76
                       is_outside_directory "$item" "$destination" || exit 75 ;;
                    f) [ ! -L "$item" ] && [ -f "$item" ] || exit 76 ;;
                    l) [ -L "$item" ] || exit 76 ;;
                    *) exit 76 ;;
                esac
                if [ "$tar_lists" = no ]; then set -- "$@" "$item"; fi
                printf '%s\000' "$item" || exit 1
            done < "$staged/selection" > "$names"
            [ -s "$names" ] || exit 76
            if [ -n "${MACTERN_FILE_JOB:-}" ]; then
                bytes=$(xargs -0 du -sk -- < "$names" 2>/dev/null | awk '{ sum += $1 } END { printf "%.0f", sum * 1024 }')
                task_budget "$bytes"
            fi
            if [ "$format" = zip ]; then
                if [ -n "$bsd" ]; then
                    settings=zip:compression-level=$option
                    if [ "$option" = 0 ]; then settings=zip:compression=store; fi
                    "$bsd" -cf "$staged/$output" --format=zip --options "$settings" --null -T "$names"
                else
                    need xargs
                    set -- -q -MM -r -y "-$option"
                    if zip -v | grep -q UNICODE_SUPPORT; then set -- "$@" -UN=UTF8; fi
                    xargs -0 zip "$@" "$staged/$output" -nw -- < "$names"
                fi
            else
                case $option in
                    none) flag=-cf ;;
                    gzip) flag=-czf ;;
                    bzip2) flag=-cjf ;;
                    xz) flag=-cJf ;;
                    *) exit 1 ;;
                esac
                if [ "$tar_lists" = yes ]; then
                    "$archiver" "$flag" "$staged/$output" --null -T "$names"
                else
                    "$archiver" "$flag" "$staged/$output" -- "$@"
                fi
            fi
        ) || exit $?
        # Linking from the private stage leaves a same-named file or directory untouched.
        ln -- "$stage/$output" . && exit 0
        ! exists "./$output" || exit 66
        exit 1
        """#

    private static let extractScript = #"""
        contents=$3
        base=$4
        folder=$5
        conflict=$6
        dates=$7
        [ ! -L "$source" ] && [ -f "$source" ] || exit 76
        if [ -n "${MACTERN_FILE_JOB:-}" ]; then task_measure "$source"; fi
        if [ -n "$folder" ] && [ "$conflict" = stop ] && exists "./$folder"; then
            exit 66
        fi
        start_stage
        mkdir -- "$stage/payload" "$stage/ready" || exit 1
        (
            cd -- "$stage/payload" || exit 1
            case $contents in
                gzip|bzip2|xz)
                    need "$contents"
                    "$contents" -dc -- "$source" > "./$base" || exit 1
                    if [ "$dates" = preserve ]; then touch -r "$source" "./$base"; fi
                    ;;
                *)
                    if [ -n "$bsd" ]; then
                        set -- -x --no-same-owner --no-same-permissions --no-acls --no-fflags --no-xattrs
                        if [ "$dates" = current ]; then set -- "$@" -m; fi
                        "$bsd" "$@" -f "$source"
                    elif [ "$contents" = zip ]; then
                        need unzip
                        set -- -qn '-^'
                        if [ "$dates" = current ]; then set -- "$@" -DD; fi
                        unzip "$@" "$source"
                    elif [ "$contents" = tar ]; then
                        need tar
                        set -- -x --no-same-owner --no-same-permissions
                        if [ "$dates" = current ]; then set -- "$@" -m; fi
                        tar "$@" -f "$source"
                    else
                        need bsdtar
                    fi
                    ;;
            esac
        ) </dev/null || exit $?

        # Restore owner access to staged directories, and strip set-ID bits before publication.
        find "$stage/payload" -type d -exec chmod u+rwx,ug-s {} \; || exit 1
        find "$stage/payload" -type f -exec chmod ug-s {} + || exit 1
        special=$(find "$stage/payload" ! -type d ! -type f ! -type l -print) || exit 1
        [ -z "$special" ] || exit 74

        publish() {
            item=$1
            stem=$2
            suffix=$3
            name=$stem$suffix
            copy=1
            while :; do
                if ! exists "./$name"; then
                    ready=$stage/ready/$name
                    if [ "$item" != "$ready" ]; then
                        mv -- "$item" "$ready" || return 1
                        item=$ready
                    fi
                    # Passing the parent directory keeps mv from treating a collision as a container.
                    if mv -n -- "$item" . && ! exists "$item"; then return 0; fi
                    exists "./$name" || return 1
                fi
                [ "$conflict" = keepBoth ] || return 66
                copy=$((copy + 1))
                name="$stem ($copy)$suffix"
            done
        }
        if [ -n "$folder" ]; then
            publish "$stage/payload" "$folder" ""
            exit $?
        fi
        set -- "$stage"/payload/.[!.]* "$stage"/payload/..?* "$stage"/payload/*
        if [ "$conflict" = stop ]; then
            # Detect existing top-level names before moving any of the extracted items.
            for entry do
                if exists "$entry" && exists "./${entry##*/}"; then exit 66; fi
            done
        fi
        for entry do
            exists "$entry" || continue
            name=${entry##*/}
            stem=$name
            suffix=
            if [ ! -d "$entry" ]; then
                case ${name#.} in
                    *.*) stem=${name%.*}; suffix=.${name##*.} ;;
                esac
            fi
            publish "$entry" "$stem" "$suffix" || exit $?
        done
        """#
}

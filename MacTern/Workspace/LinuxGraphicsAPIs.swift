import Foundation

struct LinuxGraphicsAPIs: Codable {
    private struct Implementation: Codable, Hashable {
        let version: String
        let name: String?

        var description: String {
            name.map { "\(version) · \($0)" } ?? version
        }
    }

    private let openGL: [Implementation]
    private let vulkan: [Implementation]
    private let openCL: [Implementation]
    private let absentAPIs: Set<String>?

    init?(records: [String: [String]]) {
        let openGLProfiles = Self.implementations(in: records["graphicsOpenGL"])
        // A renderer can report different OpenGL versions for core and compatibility contexts.
        openGL = Dictionary(grouping: openGLProfiles, by: \.name).values.compactMap { profiles in
            profiles.max { $0.version.compare($1.version, options: .numeric) == .orderedAscending }
        }
        vulkan = Self.implementations(in: records["graphicsVulkan"])
        openCL = Self.implementations(in: records["graphicsOpenCL"])
        absentAPIs = records["graphicsAbsent"].map(Set.init)
        guard !openGL.isEmpty || !vulkan.isEmpty || !openCL.isEmpty || absentAPIs?.isEmpty == false else { return nil }
    }

    var openGLDescription: String? { Self.describe(openGL) }
    var vulkanDescription: String? {
        Self.describe(vulkan) ?? (absentAPIs?.contains("vulkan") == true ? HostInventory.none : nil)
    }
    var openCLDescription: String? {
        Self.describe(openCL) ?? (absentAPIs?.contains("opencl") == true ? HostInventory.none : nil)
    }

    private static func implementations(in records: [String]?) -> [Implementation] {
        let implementations = (records ?? []).compactMap { line -> Implementation? in
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard let version = fields.first?.trimmingCharacters(in: .whitespaces),
                  version.wholeMatch(of: #/[1-9][0-9]*\.[0-9]+(?:\.[0-9]+)?/#) != nil else { return nil }
            let reportedName = fields.dropFirst().first?.trimmingCharacters(in: .whitespaces)
            let name = reportedName.flatMap { value in
                ["", "unknown", "n/a", "(null)"].contains(value.lowercased()) ? nil : value
            }
            return Implementation(version: version, name: name)
        }
        return Array(Set(implementations))
    }

    private static func describe(_ implementations: [Implementation]) -> String? {
        guard !implementations.isEmpty else { return nil }
        return implementations.map(\.description).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }.joined(separator: "\n")
    }

    static let remoteProbe = #"""
    command -v timeout >/dev/null 2>&1 || exit 0

    (
        (
            # SSH X11 forwarding uses a host-qualified display, which can belong to the client.
            case "${DISPLAY:-}" in
                :*|unix:*)
                    if command -v glxinfo >/dev/null 2>&1; then
                        timeout -k 1 3 glxinfo -B 2>/dev/null
                    fi
                    ;;
                *) unset DISPLAY ;;
            esac
            if command -v eglinfo >/dev/null 2>&1; then
                printf '\n'
                timeout -k 1 3 eglinfo -B 2>/dev/null
            fi
        ) | awk '
            /^[[:space:]]*$/ { renderer = "" }
            /^[[:space:]]*(Device #[0-9]+|[^:]+ platform):/ { renderer = "" }
            /^[[:space:]]*OpenGL (core profile |compatibility profile )?renderer( string)?:/ {
                renderer = $0
                sub(/^[^:]*:[[:space:]]*/, "", renderer)
            }
            /^[[:space:]]*OpenGL (core profile |compatibility profile )?version( string)?:/ {
                sub(/^[^:]*:[[:space:]]*/, "")
                if (match($0, /^[0-9]+\.[0-9]+/)) {
                    printf "graphicsOpenGL=%s\t%s\n", substr($0, 1, RLENGTH), renderer
                }
            }
        '
    ) &

    if command -v vulkaninfo >/dev/null 2>&1; then
        (
            unset DISPLAY WAYLAND_DISPLAY
            vulkan_info=$(timeout -k 1 3 vulkaninfo --summary 2>/dev/null)
            vulkan_status=$?
            printf '%s\n' "$vulkan_info" | awk -v status="$vulkan_status" '
                function emit() {
                    if (version != "") printf "graphicsVulkan=%s\t%s\n", version, name
                    name = version = ""
                }
                /^[[:space:]]*Vulkan Instance Version:/ { instance = 1 }
                /^[[:space:]]*Devices:[[:space:]]*$/ { devices = 1; next }
                devices && $0 !~ /^[[:space:]=]*$/ { device_output = 1 }
                /^[[:space:]]*GPU[[:space:]]*[0-9]+:[[:space:]]*$/ {
                    emit()
                    device = 1
                }
                device && /^[[:space:]]*deviceName[[:space:]]*=/ {
                    name = $0
                    sub(/^[^=]*=[[:space:]]*/, "", name)
                }
                device && /^[[:space:]]*apiVersion[[:space:]]*=/ {
                    sub(/^[^=]*=[[:space:]]*/, "")
                    if (match($0, /^[0-9]+\.[0-9]+(\.[0-9]+)?/)) version = substr($0, 1, RLENGTH)
                    else if (match($0, /\([0-9]+\.[0-9]+(\.[0-9]+)?\)/)) version = substr($0, RSTART + 1, RLENGTH - 2)
                }
                END {
                    emit()
                    if (status == 0 && instance && devices && !device_output) print "graphicsAbsent=vulkan"
                }
            '
        ) &
    fi

    if command -v clinfo >/dev/null 2>&1; then
        (
            opencl_info=$(timeout -k 1 3 clinfo 2>/dev/null)
            opencl_status=$?
            printf '%s\n' "$opencl_info" | awk -v status="$opencl_status" '
                /^[[:space:]]*Number of platforms[[:space:]]+0[[:space:]]*$/ {
                    if (status == 0) print "graphicsAbsent=opencl"
                }
                /^[[:space:]]*Platform Name[[:space:]]+/ {
                    name = $0
                    sub(/^[[:space:]]*Platform Name[[:space:]]+/, "", name)
                }
                /^[[:space:]]*Platform Version[[:space:]]+OpenCL[[:space:]]+/ {
                    sub(/^[[:space:]]*Platform Version[[:space:]]+OpenCL[[:space:]]+/, "")
                    if (match($0, /^[0-9]+\.[0-9]+/)) {
                        printf "graphicsOpenCL=%s\t%s\n", substr($0, 1, RLENGTH), name
                    }
                }
            '
        ) &
    fi

    wait
    """#
}

import Foundation

struct LinuxHostResources: Codable {
    struct CPUTopology: Codable {
        let sockets: Int?
        let physicalCores: Int?
        let numaNodes: Int?

        init?(fields: [String: String]) {
            let values = ["cpuSockets", "cpuPhysicalCores", "cpuNUMANodes"].map {
                fields[$0].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
            }
            sockets = values[0]
            physicalCores = values[1]
            numaNodes = values[2]
            guard sockets != nil || physicalCores != nil || numaNodes != nil else { return nil }
        }
    }

    struct Mount: Codable {
        let path: String
        private let capacity: UInt64?
        private let available: UInt64?

        init?(_ fields: [String]) {
            guard fields.count == 3, fields[2].hasPrefix("/") else { return nil }
            path = fields[2]
            func bytes(_ kibibytes: String) -> UInt64? {
                guard let blocks = UInt64(kibibytes) else { return nil }
                let (size, overflow) = blocks.multipliedReportingOverflow(by: 1024)
                return overflow ? nil : size
            }
            capacity = bytes(fields[0])
            available = bytes(fields[1])
            guard capacity != nil || available != nil else { return nil }
        }

        var spaceDescription: String {
            let free = available.map(MetricDisplay.bytes) ?? "-"
            let total = capacity.map(MetricDisplay.bytes) ?? "-"
            return String(localized: "\(free) available of \(total)")
        }
    }

    let cpuTopology: CPUTopology?
    let mounts: [Mount]
    let interfaces: [LinuxNetworkInterface]
    let mountsAbsent: Bool?
    let interfacesAbsent: Bool?
    let addressesRead: Bool?

    init(fields: [String: String], records: [String: [String]]) {
        cpuTopology = CPUTopology(fields: fields)
        mounts = (records["overviewMount"] ?? [])
            .compactMap { Mount($0.components(separatedBy: "\t")) }
            .sorted {
                if ($0.path == "/") != ($1.path == "/") { return $0.path == "/" }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }

        interfaces = LinuxNetworkInterface.collect(from: records)
        let absent = records["overviewAbsent"] ?? []
        mountsAbsent = absent.contains("mounts") ? true : nil
        interfacesAbsent = absent.contains("networkInterfaces") ? true : nil
        addressesRead = fields["overviewAddressScan"] == "complete" ? true : nil
    }

    static let remoteProbe = #"""
    if command -v lscpu >/dev/null 2>&1; then
        lscpu -b -p=CPU,SOCKET,CORE,NODE 2>/dev/null | awk -F, '
            $1 ~ /^[0-9]+$/ {
                cpus++
                if ($2 ~ /^[0-9]+$/) {
                    with_socket++
                    if (!sockets[$2]++) socket_count++
                }
                if ($3 ~ /^[0-9]+$/) {
                    with_core++
                    if (!cores[$2, $3]++) core_count++
                }
                if ($4 ~ /^[0-9]+$/) {
                    with_node++
                    if (!nodes[$4]++) node_count++
                }
            }
            END {
                if (!cpus) exit
                if (with_socket == cpus) print "cpuSockets=" socket_count
                if (with_core == cpus && with_socket == cpus) print "cpuPhysicalCores=" core_count
                if (with_node == cpus) print "cpuNUMANodes=" node_count
            }
        '
    fi
    # Online NUMA nodes include nodes that have memory but no CPUs.
    awk -F, '
        {
            total = 0
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9]+$/) total++
                else if ($i ~ /^[0-9]+-[0-9]+$/) {
                    split($i, limits, "-")
                    if (limits[2] < limits[1]) exit
                    total += limits[2] - limits[1] + 1
                } else exit
            }
            if (total > 0) print "cpuNUMANodes=" total
        }
    ' /sys/devices/system/node/online 2>/dev/null

    \#(LinuxNetworkInterface.remoteProbe)

    # Try mounted network storage too when an individual file system probe can be bounded.
    mount_df() {
        if command -v timeout >/dev/null 2>&1; then
            timeout -k 1 3 df "$@"
        else
            df "$@"
        fi
    }
    filesystem_stats=
    mounts_complete=0
    if command -v timeout >/dev/null 2>&1; then
        if filesystem_stats=$(mount_df -k --output=size,avail,fstype,target 2>/dev/null); then
            mounts_complete=1
        else
            case "$?" in 124|137) filesystem_stats= ;; esac
        fi
    fi
    if [ -z "$filesystem_stats" ]; then
        filesystem_stats=$(mount_df -kl --output=size,avail,fstype,target 2>/dev/null)
    fi
    if [ -n "$filesystem_stats" ]; then
        printf '%s\n' "$filesystem_stats" | awk -v complete="$mounts_complete" '
            NR == 1 && ($2 == "Avail" || $2 == "Available") && $3 == "Type" { next }
            $1 ~ /^[0-9]+$/ && $2 ~ /^-?[0-9]+$/ && $1 > 0 {
                target = $0
                sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "", target)
                if (target != "/" &&
                    ($3 ~ /^(tmpfs|devtmpfs|ramfs|overlay|squashfs|proc|sysfs|cgroup|cgroup2|efivarfs|debugfs|tracefs|autofs)$/ ||
                     target ~ /^\/(dev|proc|sys|run)(\/|$)/)) { filtered++; next }
                gsub(/[[:cntrl:]]/, " ", target)
                printf "overviewMount=%s\t%s\t%s\n", $1, ($2 >= 0 ? $2 : 0), target
                mounted = 1
                next
            }
            NF { incomplete = 1 }
            END { if (complete && !incomplete && filtered && !mounted) print "overviewAbsent=mounts" }
        '
    else
        mount_df -Pkl 2>/dev/null | awk '
            $2 ~ /^[0-9]+$/ && $4 ~ /^-?[0-9]+$/ && $2 > 0 {
                target = $0
                sub(/^[[:space:]]*([^[:space:]]+[[:space:]]+){5}/, "", target)
                if (target != "/" && ($1 !~ /^\/dev\// || target ~ /^\/(dev|proc|sys|run|snap)(\/|$)/)) next
                gsub(/[[:cntrl:]]/, " ", target)
                printf "overviewMount=%s\t%s\t%s\n", $2, ($4 >= 0 ? $4 : 0), target
            }
        '
    fi
    """#
}

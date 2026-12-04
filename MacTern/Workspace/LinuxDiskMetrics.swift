import Foundation

enum LinuxDiskID: Hashable {
    case mount(String)
    case device(String)

    var label: String {
        switch self {
        case .mount(let path): path
        case .device(let name): "/dev/\(name)"
        }
    }

    var isMount: Bool {
        if case .mount = self { return true }
        return false
    }
}

struct LinuxDiskSpace {
    let total: UInt64
    var used: UInt64?
    var available: UInt64?
}

struct LinuxDiskSample {
    struct Mount {
        let id: String
        let format: String?
        let physicalDisks: [String]
    }

    let space: LinuxDiskSpace?
    let mount: Mount?
    let read: Double?
    let write: Double?

    static func availableSpacePercentages(in samples: [Self?]) -> [Double?] {
        guard let mountID = samples.last.flatMap({ $0?.mount?.id }) else {
            return Array(repeating: nil, count: samples.count)
        }
        return samples.map { sample in
            guard sample?.mount?.id == mountID, let space = sample?.space else { return nil }
            return MetricReading.percentage(space.available, of: space.total)
        }
    }
}

struct LinuxDiskReading {
    private struct Block {
        let number: Substring
        let name: Substring
        let sectors: TrafficCounterPair
    }

    private struct Filesystem {
        let space: LinuxDiskSpace
        let id: Substring
        let number: Substring
        let format: Substring
        let source: Substring
    }

    private let space: LinuxDiskSpace?
    private let mount: LinuxDiskSample.Mount?
    private let block: Block?

    func sample(after previous: Self?, elapsed: TimeInterval) -> LinuxDiskSample {
        guard elapsed > 0, let block, let old = previous?.block,
              block.number == old.number, block.name == old.name,
              let read = MetricReading.delta(block.sectors.input, old.sectors.input),
              let written = MetricReading.delta(block.sectors.output, old.sectors.output) else {
            return .init(space: space, mount: mount, read: nil, write: nil)
        }
        return .init(space: space, mount: mount, read: Double(read) * 512 / elapsed, write: Double(written) * 512 / elapsed)
    }

    static func decode(_ records: [Substring]) -> [LinuxDiskID: Self] {
        var filesystems: [Substring: Filesystem] = [:]
        var namesByNumber: [Substring: Substring] = [:]
        var blockNames: [Substring: Block] = [:]
        var drives: [Substring: LinuxDiskSpace] = [:]
        var physicalDrives: Set<Substring> = []
        var backingDevices: [Substring: [Substring]] = [:]
        var btrfsDevices: [Substring: [Substring]] = [:]

        func bytes(_ value: Substring, unit: UInt64) -> UInt64? {
            guard let count = UInt64(value) else { return nil }
            let (amount, overflow) = count.multipliedReportingOverflow(by: unit)
            return overflow ? nil : amount
        }

        for record in records {
            let fields = record.split(separator: "\t", omittingEmptySubsequences: false)
            switch fields.first {
            case "fs" where fields.count == 9:
                if fields[7].hasPrefix("/"), let total = bytes(fields[3], unit: 1024), total > 0 {
                    let space = LinuxDiskSpace(total: total, used: bytes(fields[4], unit: 1024),
                                               available: bytes(fields[5], unit: 1024))
                    filesystems[fields[7]] = .init(space: space, id: fields[1], number: fields[2], format: fields[6], source: fields[8])
                }
            case "block" where fields.count == 5:
                if let read = UInt64(fields[3]), let written = UInt64(fields[4]) {
                    let block = Block(number: fields[1], name: fields[2], sectors: .init(input: read, output: written))
                    namesByNumber[block.number] = block.name
                    blockNames[block.name] = block
                }
            case "drive" where fields.count == 4:
                if let capacity = bytes(fields[2], unit: 512), capacity > 0 {
                    drives[fields[1]] = LinuxDiskSpace(total: capacity)
                    if fields[3] == "1" { physicalDrives.insert(fields[1]) }
                }
            case "backing" where fields.count == 3:
                backingDevices[fields[1], default: []].append(fields[2])
            case "btrfs" where fields.count == 3:
                btrfsDevices[fields[1], default: []].append(fields[2])
            default:
                break
            }
        }

        func physicalDisks(for devices: [Substring]) -> [String] {
            var pending = devices
            var visited: Set<Substring> = []
            var result: [String] = []
            while let name = pending.popLast() {
                guard visited.insert(name).inserted else { continue }
                if let backing = backingDevices[name] {
                    pending.append(contentsOf: backing)
                } else if physicalDrives.contains(name) {
                    result.append("/dev/\(name)")
                }
            }
            return result.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }

        var disks: [LinuxDiskID: Self] = [:]
        for (path, filesystem) in filesystems {
            let name = namesByNumber[filesystem.number]
            // Btrfs subvolumes can have anonymous device numbers. Their source identifies a member of the pool.
            let member = filesystem.source.split(separator: "/").last ?? name
            let devices = filesystem.format == "btrfs"
                ? member.flatMap { device in btrfsDevices.values.first { $0.contains(device) } } ?? []
                : name.map { [$0] } ?? []
            let mount = LinuxDiskSample.Mount(id: String(filesystem.id),
                                             format: filesystem.format.isEmpty ? nil : String(filesystem.format),
                                             physicalDisks: physicalDisks(for: devices))
            disks[.mount(String(path))] = .init(space: filesystem.space, mount: mount, block: nil)
        }
        for (name, space) in drives {
            disks[.device(String(name))] = .init(space: space, mount: nil, block: blockNames[name])
        }
        return disks
    }

    static let remoteProbe = #"""
    disk_df() {
        if command -v timeout >/dev/null 2>&1; then
            timeout -k 1 3 df "$@"
        else
            df "$@"
        fi
    }
    filesystem_stats=$(disk_df -Pkl 2>/dev/null) || filesystem_stats=$(disk_df -Pk / 2>/dev/null)
    mount_info=/proc/self/mountinfo
    [ -r "$mount_info" ] || mount_info=/dev/null
    disk_tab=$(printf '\t')
    printf '%s\n' "$filesystem_stats" | awk '
        FILENAME != "-" {
            target = $5
            gsub(/\\040/, " ", target)
            gsub(/\\134/, "\\", target)
            mount_ids[target] = $1
            devices[target] = $3
            for (i = 7; i < NF; ++i) {
                if ($i == "-") {
                    types[target] = $(i + 1)
                    mount_sources[target] = $(i + 2)
                    break
                }
            }
            next
        }
        match($0, /[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+-?[0-9]+[[:space:]]+[0-9]+%[[:space:]]+/) {
            source = substr($0, 1, RSTART - 1)
            target = substr($0, RSTART + RLENGTH)
            columns = substr($0, RSTART, RLENGTH)
            sub(/^[[:space:]]+/, "", columns)
            split(columns, sizes, /[[:space:]]+/)
            if (target !~ /^\// || sizes[1] == 0) next
            if (target != "/" &&
                (target ~ /^\/(dev|proc|sys|run)(\/|$)/ ||
                 source ~ /^\/dev\/loop[0-9]+$/ ||
                 types[target] ~ /^(tmpfs|devtmpfs|ramfs|overlay|squashfs|proc|sysfs|cgroup|cgroup2|autofs)$/ ||
                 (!(target in devices) && source !~ /^\/dev\//))) next
            if (target ~ /[[:cntrl:]]/) next
            backing = types[target] == "btrfs" ? mount_sources[target] : ""
            gsub(/\\040/, " ", backing)
            gsub(/\\134/, "\\", backing)
            available = sizes[3] < 0 ? "0" : sizes[3]
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", mount_ids[target], devices[target], sizes[1], sizes[2], available, types[target], target, backing
        }
    ' "$mount_info" - | while IFS= read -r record; do
        backing=${record##*"$disk_tab"}
        case "$backing" in
            /dev/*)
                if [ -L "$backing" ]; then
                    backing=$(readlink -f -- "$backing" 2>/dev/null) || backing=
                fi
                ;;
            *) backing= ;;
        esac
        printf 'disk\tfs\t%s\t%s\n' "${record%"$disk_tab"*}" "$backing"
    done
    # Read counters for each block device once. Partitions and layered devices are never summed.
    awk 'NF >= 10 {printf "disk\tblock\t%s:%s\t%s\t%s\t%s\n", $1, $2, $3, $6, $10}' /proc/diskstats 2>/dev/null
    for block in /sys/block/*; do
        name=${block##*/}
        case "$name" in loop[0-9]*|ram[0-9]*|zram[0-9]*|sr[0-9]*) continue ;; esac
        if [ -r "$block/size" ] && read -r size < "$block/size"; then
            physical=0
            [ ! -e "$block/device" ] || physical=1
            printf 'disk\tdrive\t%s\t%s\t%s\n' "$name" "$size" "$physical"
        fi
        for partition in "$block"/*/partition; do
            if [ -r "$partition" ]; then
                part=${partition%/partition}
                printf 'disk\tbacking\t%s\t%s\n' "${part##*/}" "$name"
            fi
        done
        for lower in "$block"/slaves/*; do
            if [ -e "$lower" ]; then
                printf 'disk\tbacking\t%s\t%s\n' "$name" "${lower##*/}"
            fi
        done
    done
    for members in /sys/fs/btrfs/*/devices; do
        pool=${members%/devices}
        for member in "$members"/*; do
            if [ -e "$member" ]; then
                printf 'disk\tbtrfs\t%s\t%s\n' "${pool##*/}" "${member##*/}"
            fi
        done
    done
    """#
}

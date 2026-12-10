import Foundation

enum SSHPlatformMetrics {
    static func read(_ host: HostProfile, using ssh: OpenSSH, platform: SSHPlatform) async throws -> MetricReading {
        let text = if platform == .windows {
            try await ssh.run(SSHPlatform.powerShell(windowsProbe), on: host, timeout: 15)
        } else {
            try await SSHRemoteShell(host: host, ssh: ssh).run(macProbe, [], timeout: 12).checkedText()
        }
        return try decode(text)
    }

    static func decode(_ text: String) throws -> MetricReading {
        var values: [Substring: Substring] = [:]
        var counters: [String: TrafficCounterPair] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t")
            if fields.count == 4, fields[0] == "network", let rx = UInt64(fields[1]), let tx = UInt64(fields[2]) {
                counters[String(fields[3])] = TrafficCounterPair(input: rx, output: tx)
            } else if fields.count == 2 {
                values[fields[0]] = fields[1]
            }
        }
        let memory = values["memory"].flatMap { UInt64($0) }
        let free = values["free"].flatMap { UInt64($0) }
        let disk = values["disk"].flatMap { UInt64($0) }
        let available = values["diskFree"].flatMap { UInt64($0) }
        let cpu = values["cpu"].flatMap(Double.init).flatMap { (0...100).contains($0) ? $0 : nil }
        let ticks = values["cpuTotal"].flatMap { UInt64($0) }
        let idle = values["cpuIdle"].flatMap { UInt64($0) }
        guard memory != nil || disk != nil || cpu != nil || ticks != nil || !counters.isEmpty else {
            throw MacTernError(message: String(localized: "The host did not return monitoring data."))
        }
        return MetricReading(cpuTotal: ticks, cpuIdle: idle, cpuPercent: cpu,
                             memoryUsed: MetricReading.delta(memory, free), memoryTotal: memory,
                             diskUsed: MetricReading.delta(disk, available), diskTotal: disk,
                             uptime: values["uptime"].flatMap(Double.init), networkCounters: counters)
    }

    static let macProbe = #"""
        page_size=$(sysctl -n hw.pagesize 2>/dev/null)
        memory=$(sysctl -n hw.memsize 2>/dev/null)
        if [ -n "$memory" ]; then printf 'memory\t%s\n' "$memory"; fi
        /usr/bin/vm_stat 2>/dev/null | awk -v page="$page_size" '
            /^Pages (free|inactive|speculative):/ { available += $NF; found=1 }
            END { if (found && page > 0) printf "free\t%.0f\n", available * page }
        '
        volume=/System/Volumes/Data
        [ -d "$volume" ] || volume=/
        df -Pk "$volume" 2>/dev/null | awk 'NR == 2 {printf "disk\t%.0f\ndiskFree\t%.0f\n", $2 * 1024, $4 * 1024}'
        boot=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*sec = \([0-9][0-9]*\),.*/\1/p')
        if [ -n "$boot" ]; then printf 'uptime\t%s\n' "$(($(date +%s) - boot))"; fi
        /usr/sbin/netstat -ibn 2>/dev/null | awk '
            NR == 1 {
                columns=NF
                for (i=1; i<=NF; i++) {
                    if ($i == "Ibytes") rx=i
                    if ($i == "Obytes") tx=i
                }
            }
            rx && tx && $3 ~ /^<Link#/ && ($1 ~ /^en[0-9]+$/ || $1 ~ /^pdp_ip[0-9]+$/) {
                offset=NF-columns
                inb=$(rx+offset); outb=$(tx+offset)
                if (inb ~ /^[0-9]+$/ && outb ~ /^[0-9]+$/) printf "network\t%s\t%s\t%s\n", inb, outb, $1
            }
        '
        /usr/bin/top -l 2 -s 1 -n 0 -stats pid 2>/dev/null | awk '
            /^CPU usage:/ {
                for (i=2; i<=NF; i++) if ($i == "idle" && $(i-1) ~ /^[0-9.]+%$/) idle=$(i-1)
            }
            END { if (idle != "") printf "cpu\t%.2f\n", 100 - idle }
        '
        """#

    static let windowsProbe = #"""
        try {
            \#(SSHPlatform.windowsMemory)
            "memory`t$($memory.TotalPhysicalMemory)"
            "free`t$($memory.AvailablePhysicalMemory)"
        } catch {}
        try {
            \#(SSHPlatform.windowsCounters)
            "uptime`t$([math]::Floor([MacTern.SystemCounters]::GetTickCount64() / 1000))"
            [uint64]$idle = 0; [uint64]$kernel = 0; [uint64]$user = 0
            if ([MacTern.SystemCounters]::GetSystemTimes([ref]$idle, [ref]$kernel, [ref]$user)) {
                "cpuTotal`t$($kernel + $user)"
                "cpuIdle`t$idle"
            }
        } catch {}
        try {
            $disk = [IO.DriveInfo]::new($env:SystemDrive)
            "disk`t$($disk.TotalSize)"
            "diskFree`t$($disk.TotalFreeSpace)"
        } catch {}
        foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($adapter.OperationalStatus -ne 'Up' -or $adapter.NetworkInterfaceType -eq 'Loopback') { continue }
            try {
                $stats = $adapter.GetIPStatistics()
                "network`t$($stats.BytesReceived)`t$($stats.BytesSent)`t$($adapter.Id)"
            } catch {}
        }
        exit 0
        """#
}

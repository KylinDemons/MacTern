import Foundation

struct LinuxSensorChannel: Identifiable {
    enum Kind: String {
        case temperature = "temp"
        case fan = "fan"
        case voltage = "in"
        case current = "curr"
        case power = "power"
        case energy = "energy"
        case humidity = "humidity"

        init?(channel: String) {
            let prefix = channel.prefix { !$0.isNumber }
            guard prefix.count < channel.count else { return nil }
            self.init(rawValue: String(prefix))
        }

        var sysfsDivisor: Double {
            switch self {
            case .fan: 1
            case .power, .energy: 1_000_000
            case .temperature, .voltage, .current, .humidity: 1_000
            }
        }

        func formatted(_ value: Double) -> String {
            let number = value.formatted(.number.precision(.fractionLength(0...2)))
            switch self {
            case .temperature: return "\(number) °C"
            case .fan: return String(localized: "\(number) RPM")
            case .voltage: return "\(number) V"
            case .current: return "\(number) A"
            case .power: return "\(number) W"
            case .energy: return "\(number) J"
            case .humidity: return "\(number)%"
            }
        }
    }

    let id: String
    let name: String
    let kind: Kind
    let value: Double
    var minimum: Double?
    var maximum: Double?
    var critical: Double?
    var alarm = false
}

struct LinuxSensorDevice: Identifiable {
    let id: String
    let name: String
    let location: String?
    var channels: [LinuxSensorChannel]

    var hottest: LinuxSensorChannel? {
        channels.lazy.filter { $0.kind == .temperature }.max { $0.value < $1.value }
    }

    var title: String {
        guard let location, name != location else { return name }
        return "\(name) · \(location)"
    }

    static func nvidia(_ gpus: [LinuxGPU]) -> [Self] {
        gpus.filter { $0.vendor == .nvidia }.compactMap { gpu in
            var channels: [LinuxSensorChannel] = []
            if let temperature = gpu.temperature {
                channels.append(.init(id: "temp1", name: String(localized: "Temperature"),
                                      kind: .temperature, value: temperature))
            }
            if let power = gpu.powerDraw {
                channels.append(.init(id: "power1", name: String(localized: "Power Draw"), kind: .power,
                                      value: power, maximum: gpu.powerLimit))
            }
            guard !channels.isEmpty else { return nil }
            return .init(id: "nvidia:\(gpu.id)", name: gpu.label, location: nil, channels: channels)
        }
    }
}

enum LinuxSensorService {
    static func read(_ host: HostProfile, using ssh: OpenSSH) async throws -> [LinuxSensorDevice] {
        let output = try await ssh.run("sh -c " + RemoteFileShell.quote(script), on: host, timeout: 4)
        return decode(output)
    }

    static func decode(_ output: String) -> [LinuxSensorDevice] {
        var lines = output.split(whereSeparator: \.isNewline)
        guard let format = lines.first else { return [] }
        lines.removeFirst()
        let devices: [LinuxSensorDevice]
        switch format {
        case "sensors": devices = decodeSensors(lines)
        case "hwmon": devices = decodeHWMON(lines)
        default: return []
        }
        return devices.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private struct Feature {
        let label: String
        var fields: [String: Double] = [:]
    }

    private static func decodeSensors(_ lines: [Substring]) -> [LinuxSensorDevice] {
        var devices: [LinuxSensorDevice] = []
        var chip = ""
        var adapter: String?
        var label = ""
        var features: [String: Feature] = [:]

        func finishDevice() {
            let channels: [LinuxSensorChannel] = features.keys.sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }.compactMap { id in
                guard let kind = LinuxSensorChannel.Kind(channel: id), let feature = features[id],
                      let value = feature.fields["input"] ?? feature.fields["average"] else { return nil }
                return .init(id: id, name: feature.label, kind: kind, value: value,
                             minimum: feature.fields["min"], maximum: feature.fields["max"] ?? feature.fields["cap"],
                             critical: feature.fields["crit"], alarm: feature.fields["alarm"] == 1)
            }
            if !chip.isEmpty, !channels.isEmpty {
                devices.append(.init(id: "sensors:\(chip)", name: chip, location: adapter, channels: channels))
            }
            adapter = nil
            label = ""
            features.removeAll()
        }

        for line in lines {
            if line.first?.isWhitespace == true {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, let value = number(parts[1]) else { continue }
                let key = parts[0].trimmingCharacters(in: .whitespaces).split(separator: "_", maxSplits: 1)
                guard key.count == 2 else { continue }
                let id = String(key[0])
                features[id, default: Feature(label: label.isEmpty ? id : label)].fields[String(key[1])] = value
            } else if line.hasPrefix("Adapter:") {
                adapter = line.dropFirst("Adapter:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasSuffix(":") {
                label = String(line.dropLast())
            } else {
                finishDevice()
                chip = String(line)
            }
        }
        finishDevice()
        return devices
    }

    private static func decodeHWMON(_ lines: [Substring]) -> [LinuxSensorDevice] {
        var devices: [LinuxSensorDevice] = []
        var zones: [LinuxSensorDevice] = []
        for line in lines {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            switch fields.first {
            case "device" where fields.count == 4:
                devices.append(.init(id: String(fields[1]), name: String(fields[2]), location: String(fields[3]), channels: []))
            case "channel" where fields.count == 8:
                let id = String(fields[1])
                guard !devices.isEmpty, let kind = LinuxSensorChannel.Kind(channel: id),
                      let raw = number(fields[3]) else { continue }
                let divisor = kind.sysfsDivisor
                let channel = LinuxSensorChannel(id: id, name: fields[2].isEmpty ? id : String(fields[2]),
                                                 kind: kind, value: raw / divisor,
                                                 minimum: number(fields[4]).map { $0 / divisor },
                                                 maximum: number(fields[5]).map { $0 / divisor },
                                                 critical: number(fields[6]).map { $0 / divisor },
                                                 alarm: fields[7] == "1")
                devices[devices.count - 1].channels.append(channel)
            case "zone" where fields.count == 4:
                guard let value = number(fields[3]) else { continue }
                let channel = LinuxSensorChannel(id: "temp1", name: String(localized: "Temperature"),
                                                 kind: .temperature, value: value / 1_000)
                zones.append(.init(id: "thermal:\(fields[1])", name: String(fields[2]),
                                   location: String(fields[1]), channels: [channel]))
            default:
                break
            }
        }
        let hwmonTemperatures = Set(devices.filter { $0.hottest != nil }.map(\.name))
        return devices.filter { !$0.channels.isEmpty } + zones.filter { !hwmonTemperatures.contains($0.name) }
    }

    private static func number(_ text: Substring) -> Double? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
        return value
    }

    static let script = #"""
    export LC_ALL=C
    if command -v sensors >/dev/null 2>&1 &&
        readings=$(sensors -u 2>/dev/null) && [ -n "$readings" ]; then
        printf 'sensors\n%s\n' "$readings"
        exit 0
    fi

    printf 'hwmon\n'
    tab=$(printf '\t')
    for chip in /sys/class/hwmon/hwmon*; do
        [ -r "$chip/name" ] && read -r name 2>/dev/null < "$chip/name" || continue
        target=$(readlink "$chip" 2>/dev/null) || target=$chip
        location=${target%/hwmon/hwmon*}
        case "$location" in */virtual|*/hwmon) location=$target ;; esac
        printf 'device\t%s\t%s\t%s\n' "$location:$name" "$name" "${location##*/}"
        for path in "$chip"/temp[0-9]*_input "$chip"/fan[0-9]*_input "$chip"/in[0-9]*_input \
                    "$chip"/curr[0-9]*_input "$chip"/power[0-9]*_input "$chip"/power[0-9]*_average \
                    "$chip"/energy[0-9]*_input "$chip"/humidity[0-9]*_input; do
            stem=${path%_*}
            case "$path" in *_average) [ ! -r "${stem}_input" ] || continue ;; esac
            [ -r "$path" ] && read -r value 2>/dev/null < "$path" || continue
            label= minimum= maximum= critical= alarm=
            [ ! -r "${stem}_label" ] || read -r label 2>/dev/null < "${stem}_label"
            [ ! -r "${stem}_min" ] || read -r minimum 2>/dev/null < "${stem}_min"
            [ ! -r "${stem}_max" ] || read -r maximum 2>/dev/null < "${stem}_max"
            [ -n "$maximum" ] || [ ! -r "${stem}_cap" ] || read -r maximum 2>/dev/null < "${stem}_cap"
            [ ! -r "${stem}_crit" ] || read -r critical 2>/dev/null < "${stem}_crit"
            [ ! -r "${stem}_alarm" ] || read -r alarm 2>/dev/null < "${stem}_alarm"
            case "$label" in *"$tab"*) label= ;; esac
            printf 'channel\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${stem##*/}" "$label" "$value" "$minimum" "$maximum" "$critical" "$alarm"
        done
    done
    for zone in /sys/class/thermal/thermal_zone*; do
        [ -r "$zone/type" ] && read -r name 2>/dev/null < "$zone/type" || continue
        [ -r "$zone/temp" ] && read -r value 2>/dev/null < "$zone/temp" || continue
        printf 'zone\t%s\t%s\t%s\n' "${zone##*/}" "$name" "$value"
    done
    """#
}

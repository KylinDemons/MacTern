import AppKit
import Charts
import SwiftUI

struct ConnectivityWorkspace: View {
    private typealias Probe = ConnectivityProbe

    private struct Report {
        let target: String
        var address: Probe.Address?
        var replies: [Int: Double] = [:]
        var sent: Int?
        var hops: [Probe.Hop] = []
        var checks: [Probe.Check] = []
        var dns: Probe.DNSResult?
        var output: [String] = []
        var status: String?

        var copyText: String {
            var lines = [target, address?.value == target ? nil : address?.value, status].compactMap { $0 }
            lines += checks.map { "\($0.id): \($0.detail)" }
            if let dns {
                lines += [dns.server ?? String(localized: "System Resolver"), dns.status]
                if let milliseconds = dns.milliseconds {
                    lines.append(String(localized: "\(milliseconds.formatted()) ms"))
                }
                lines += dns.records.map { [$0.name, $0.ttl, $0.type, $0.value].compactMap { $0 }.joined(separator: " ") }
            }
            return (lines + output).joined(separator: "\n")
        }
    }

    @State private var mode: Probe.Mode = .ping
    @State private var target = ""
    @State private var pingFamily: Probe.Family = .automatic
    @State private var traceFamily: Probe.Family = .automatic
    @State private var count = "10"
    @State private var interval = 1.0
    @State private var maxHops = "30"
    @State private var testTCP = false
    @State private var port = "443"
    @State private var directDNS = false
    @State private var server = ""
    @State private var recordType: Probe.RecordType = .a
    @State private var reports: [Probe.Mode: Report] = [:]
    @State private var activeID: UUID?
    @State private var runTask: Task<Void, Never>?
    @State private var issue: String?
    @State private var showOutput = false

    private var isRunning: Bool { activeID != nil }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Test", selection: $mode) {
                ForEach(Probe.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .appAccentTint()
            .frame(maxWidth: 440)
            .disabled(isRunning)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()
            controls
            Divider()
            if let report = reports[mode] {
                results(report)
            } else {
                ContentUnavailableView {
                    Label {
                        Text("Ready to Test")
                    } icon: {
                        Image(systemName: WorkspaceSection.connectivity.icon)
                            .font(.system(size: 56))
                            .foregroundStyle(.appAccent)
                    }
                } description: {
                    Text("Enter a host name or IP address to start a test.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: mode) {
            issue = nil
            showOutput = false
        }
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in stop() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                TextField("Target", text: $target, prompt: Text("Host name or IP address"))
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("connectivity-target")
                switch mode {
                case .ping:
                    familyPicker($pingFamily)
                    numberField("Packet Count", text: $count)
                    Picker("Interval", selection: $interval) {
                        ForEach([0.5, 1, 2, 5], id: \.self) { seconds in
                            Text("\(seconds.formatted()) s").tag(seconds)
                        }
                    }
                case .trace:
                    familyPicker($traceFamily)
                    numberField("Maximum Hops", text: $maxHops)
                case .ipv6:
                    Toggle("Test a TCP Port", isOn: $testTCP)
                    if testTCP {
                        numberField("TCP Port", text: $port)
                    }
                case .dns:
                    Toggle("Specify DNS Server", isOn: $directDNS)
                        .onChange(of: directDNS) {
                            if !directDNS, !Probe.RecordType.systemTypes.contains(recordType) { recordType = .a }
                        }
                    if directDNS {
                        TextField("DNS Server", text: $server, prompt: Text("Host name or IP address"))
                            .autocorrectionDisabled()
                    }
                    Picker("Record Type", selection: $recordType) {
                        ForEach(directDNS ? Probe.RecordType.allCases : Probe.RecordType.systemTypes, id: \.self) {
                            Text(verbatim: $0.rawValue).tag($0)
                        }
                    }
                }
            }
            .formStyle(.columns)
            .disabled(isRunning)
            .onSubmit { if !isRunning { start() } }

            if let issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                if isRunning {
                    Button("Stop Test", action: stop)
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Start Test", action: start)
                        .buttonStyle(.borderedProminent)
                        .appAccentTint()
                        .keyboardShortcut(.defaultAction)
                        .disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func numberField(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: text)
                .labelsHidden()
                .frame(width: 88)
        }
    }

    private func familyPicker(_ selection: Binding<Probe.Family>) -> some View {
        Picker("IP Protocol", selection: selection) {
            ForEach(Probe.Family.allCases, id: \.self) { Text($0.title).tag($0) }
        }
    }

    private func results(_ report: Report) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(report.target).font(.headline).textSelection(.enabled)
                    if let address = report.address {
                        if address.value != report.target {
                            Text(address.value)
                                .font(.callout.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Text(address.family.title)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isRunning {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Testing Connectivity")
                    }
                    Button("Copy Result", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report.copyText, forType: .string)
                    }
                }

                if let status = report.status {
                    Text(status).foregroundStyle(.secondary).textSelection(.enabled)
                }

                switch mode {
                case .ping:
                    pingResults(report)
                case .trace:
                    traceResults(report.hops)
                case .ipv6:
                    ipv6Results(report.checks)
                case .dns:
                    if let dns = report.dns { dnsResults(dns) }
                }

                if !report.output.isEmpty {
                    DisclosureGroup("Raw Output", isExpanded: $showOutput) {
                        Text(report.output.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(.top, 6)
                    }
                }
            }
            .padding(20)
        }
    }

    private func pingResults(_ report: Report) -> some View {
        let last = max(report.sent ?? 0, report.replies.keys.max() ?? 0)
        let values = report.replies.values
        var segments: [Int: Int] = [:]
        for sequence in report.replies.keys.sorted() {
            segments[sequence] = segments[sequence - 1] ?? sequence
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                metric("Packets Sent", report.sent.map(String.init) ?? "—")
                metric("Packets Received", String(values.count))
                metric("Packet Loss", report.sent.flatMap { sent in
                    sent > 0 ? (Double(max(0, sent - values.count)) / Double(sent)).formatted(.percent.precision(.fractionLength(0...1))) : nil
                } ?? "—")
                Spacer(minLength: 0)
            }
            HStack(spacing: 18) {
                metric("Minimum RTT", timing(values.min()))
                metric("Average RTT", timing(values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)))
                metric("Maximum RTT", timing(values.max()))
                Spacer(minLength: 0)
            }
            if last > 0 {
                Chart {
                    ForEach(1...last, id: \.self) { sequence in
                        if let time = report.replies[sequence] {
                            LineMark(x: .value("Packet", sequence), y: .value("RTT", time),
                                     series: .value("Reply Series", segments[sequence] ?? sequence))
                            PointMark(x: .value("Packet", sequence), y: .value("RTT", time))
                        } else {
                            PointMark(x: .value("Packet", sequence), y: .value("RTT", 0))
                                .symbol(.cross)
                                .foregroundStyle(.orange)
                                .accessibilityLabel(Text("Packet Without Reply"))
                        }
                    }
                }
                .chartXScale(domain: 1...max(2, last))
                .chartXAxisLabel("Packet")
                .chartYAxisLabel("RTT (ms)")
                .frame(height: 190)
                if report.sent != nil && values.count < last {
                    Label("Packets without a reply are marked on the baseline.", systemImage: "plus")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func metric(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.title3, design: .monospaced)).monospacedDigit()
        }
        .frame(minWidth: 94, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func timing(_ time: Double?) -> String {
        guard let time else { return "—" }
        return String(localized: "\(time.formatted(.number.precision(.fractionLength(0...3)))) ms")
    }

    private func traceResults(_ hops: [Probe.Hop]) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 8) {
            if !hops.isEmpty {
                GridRow {
                    Text("Hop").font(.headline)
                    Text("Responder").font(.headline)
                    Text("RTT").font(.headline)
                }
                Divider()
            }
            ForEach(hops) { hop in
                ForEach(Array(hop.replies.enumerated()), id: \.offset) { index, reply in
                    GridRow {
                        Text(index == 0 ? String(hop.id) : "").monospacedDigit()
                        if let address = reply.address {
                            Text(address).monospaced().textSelection(.enabled)
                        } else {
                            Text("No Reply").foregroundStyle(.secondary)
                        }
                        Text(reply.timing).monospaced().textSelection(.enabled)
                    }
                }
                Divider()
            }
        }
    }

    private func ipv6Results(_ checks: [Probe.Check]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(checks) { check in
                GridRow {
                    let symbol = switch check.outcome {
                    case .passed: "checkmark.circle.fill"
                    case .failed: "exclamationmark.circle"
                    case .skipped: "minus.circle"
                    }
                    Image(systemName: symbol)
                        .foregroundStyle(check.outcome == .passed ? Color.green : Color.secondary)
                        .accessibilityLabel(check.outcome == .passed ? Text("Passed") :
                                            (check.outcome == .failed ? Text("Failed") : Text("Skipped")))
                    Text(check.id == "Route" ? String(localized: "IPv6 Route") : check.id).font(.headline)
                    Text(check.detail).textSelection(.enabled)
                }
            }
        }
    }

    private func dnsResults(_ dns: Probe.DNSResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("DNS Resolver") { Text(dns.server ?? String(localized: "System Resolver")).textSelection(.enabled) }
            LabeledContent("DNS Response") { Text(dns.status).textSelection(.enabled) }
            LabeledContent("Query Time") { Text(timing(dns.milliseconds)) }
            ForEach(Array(dns.records.enumerated()), id: \.offset) { _, record in
                LabeledContent {
                    Text(record.value).monospaced().textSelection(.enabled)
                } label: {
                    VStack(alignment: .leading) {
                        Text(record.name).textSelection(.enabled)
                        if let ttl = record.ttl {
                            Text("\(record.type) · TTL \(ttl)").foregroundStyle(.secondary)
                        } else {
                            Text(record.type).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func makeRequest() throws -> Probe.Request {
        guard let name = Probe.target(from: target) else {
            throw MacTernError(message: String(localized: "Enter a valid host name or IP address."))
        }
        let literal = Probe.literalFamily(name)
        var request = Probe.Request(mode: mode, target: name)
        switch mode {
        case .ping:
            guard let packets = Int(count), (1...100).contains(packets) else {
                throw MacTernError(message: String(localized: "Packet count must be between 1 and 100."))
            }
            request.family = pingFamily
            request.count = packets
            request.interval = interval
        case .trace:
            guard let hops = Int(maxHops), (1...64).contains(hops) else {
                throw MacTernError(message: String(localized: "Maximum hops must be between 1 and 64."))
            }
            request.family = traceFamily
            request.maxHops = hops
        case .ipv6:
            request.family = .ipv6
            if testTCP {
                guard let number = UInt16(port), number > 0 else {
                    throw MacTernError(message: String(localized: "TCP port must be between 1 and 65535."))
                }
                request.tcpPort = number
            }
        case .dns:
            if recordType == .ptr && literal == nil {
                throw MacTernError(message: String(localized: "Enter an IP address for a PTR lookup."))
            }
            if recordType != .ptr && literal != nil {
                throw MacTernError(message: String(localized: "Enter a host name for this DNS record type."))
            }
            request.recordType = recordType
            if directDNS {
                guard let server = Probe.target(from: server) else {
                    throw MacTernError(message: String(localized: "Enter a valid DNS server name or IP address."))
                }
                request.dnsServer = server
            }
        }
        if let literal, request.family != .automatic, request.family != literal {
            throw MacTernError(message: String(localized: "The target address does not match the selected IP protocol."))
        }
        return request
    }

    private func start() {
        guard !isRunning else { return }
        let request: Probe.Request
        do {
            request = try makeRequest()
        } catch {
            issue = error.localizedDescription
            return
        }
        issue = nil
        showOutput = false
        reports[request.mode] = Report(target: request.target)
        let id = UUID()
        activeID = id
        runTask = Task {
            do {
                for try await event in Probe.events(for: request) {
                    guard activeID == id else { return }
                    apply(event, to: request.mode)
                }
            } catch {
                guard activeID == id else { return }
                reports[request.mode]?.status = error.localizedDescription
            }
            guard activeID == id else { return }
            activeID = nil
            runTask = nil
        }
    }

    private func apply(_ event: Probe.Event, to mode: Probe.Mode) {
        switch event {
        case .address(let address): reports[mode]?.address = address
        case .pingReply(let sequence, let milliseconds):
            if reports[mode]?.replies[sequence] == nil { reports[mode]?.replies[sequence] = milliseconds }
        case .pingSent(let sent): reports[mode]?.sent = sent
        case .hop(let hop): reports[mode]?.hops.append(hop)
        case .check(let check): reports[mode]?.checks.append(check)
        case .dns(let dns): reports[mode]?.dns = dns
        case .output(let line): reports[mode]?.output.append(line)
        case .status(let status): reports[mode]?.status = status
        }
    }

    private func stop() {
        guard isRunning else { return }
        activeID = nil
        runTask?.cancel()
        runTask = nil
        reports[mode]?.status = String(localized: "Connectivity Test Stopped")
    }
}

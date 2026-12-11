import AppKit
import Charts
import SwiftUI

struct Iperf3Workspace: View {
    private enum Mode: CaseIterable {
        case client, server

        var title: LocalizedStringResource {
            switch self {
            case .client: "Client"
            case .server: "Server"
            }
        }
    }

    @State private var mode = Mode.client
    @State private var host = ""
    @State private var bindAddress = ""
    @State private var port = "5201"
    @State private var transport = Iperf3.Transport.tcp
    @State private var direction = Iperf3.Direction.upload
    @State private var duration = "10"
    @State private var streams = "1"
    @State private var udpBitrate = "10"
    @State private var runTask: Task<Void, Never>?
    @State private var isStopping = false
    @State private var wasStopped = false
    @State private var isListening = false
    @State private var activeTest: Iperf3.Client?
    @State private var samples: [Iperf3.Interval] = []
    @State private var result: Iperf3.Summary?
    @State private var serverLog: [String] = []
    @State private var issue: String?

    private var isRunning: Bool { runTask != nil }
    private var hasOutput: Bool {
        switch mode {
        case .client: result != nil || !samples.isEmpty
        case .server: !serverLog.isEmpty
        }
    }

    private var progressTitle: LocalizedStringKey {
        if isStopping { return "Stopping…" }
        return mode == .client ? "Testing Throughput…" : "Starting Server…"
    }

    private var stoppedTitle: LocalizedStringKey {
        mode == .client ? "Test Stopped" : "Server Stopped"
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .appAccentTint()
            .labelsHidden()
            .fixedSize()
            .disabled(isRunning)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            Divider()
            controls
            Divider()
            content
        }
        .onChange(of: mode) { clearOutput() }
        .onDisappear { runTask?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            runTask?.cancel()
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Form {
                let addressTitle: LocalizedStringKey = mode == .client ? "Server Address" : "Listen Address"
                LabeledContent(addressTitle) {
                    HStack(spacing: 14) {
                        TextField(addressTitle, text: mode == .client ? $host : $bindAddress,
                                  prompt: mode == .client ? Text("Hostname or IP address") : Text("All Interfaces"))
                        Text("Port").accessibilityHidden(true)
                        numericField("Port", text: $port)
                    }
                    .labelsHidden()
                    .autocorrectionDisabled()
                }

                if mode == .client {
                    LabeledContent("Protocol") {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 14) {
                                protocolPicker
                                directionPicker
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                protocolPicker
                                directionPicker
                            }
                        }
                    }

                    LabeledContent("Duration (seconds)") {
                        HStack(spacing: 14) {
                            numericField("Duration (seconds)", text: $duration)
                            Text("Parallel Streams").accessibilityHidden(true)
                            numericField("Parallel Streams", text: $streams)
                        }
                    }

                    if transport == .udp {
                        LabeledContent("UDP Bitrate") {
                            HStack(spacing: 8) {
                                numericField("Target Bitrate per Stream (Mbps)", text: $udpBitrate)
                                Text("Mbps per stream")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
            .formStyle(.columns)
            .frame(maxWidth: 620)
            .disabled(isRunning)
            .onSubmit(start)

            actionButton
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var protocolPicker: some View {
        Picker("Protocol", selection: $transport) {
            ForEach(Iperf3.Transport.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .appAccentTint()
        .labelsHidden()
        .fixedSize()
    }

    private var directionPicker: some View {
        HStack(spacing: 8) {
            Text("Direction").accessibilityHidden(true)
            Picker("Direction", selection: $direction) {
                ForEach(Iperf3.Direction.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .appAccentTint()
            .labelsHidden()
            .fixedSize()
        }
        .fixedSize()
    }

    private func numericField(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
        TextField(title, text: text)
            .labelsHidden()
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(width: 68)
    }

    private var actionButton: some View {
        Group {
            if isRunning {
                Button(action: stop) {
                    Text(mode == .client ? "Stop Speed Test" : "Stop Server")
                        .frame(minWidth: 104)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isStopping)
            } else {
                Button(action: start) {
                    Text(mode == .client ? "Start Speed Test" : "Start Server")
                        .frame(minWidth: 104)
                }
                .buttonStyle(.borderedProminent)
                .appAccentTint()
                .keyboardShortcut(.defaultAction)
                .disabled(mode == .client && host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .controlSize(.large)
    }

    private var content: some View {
        Group {
            if hasOutput {
                resultsPanel
            } else if let issue {
                ContentUnavailableView {
                    Label(mode == .client ? "Speed Test Failed" : "iperf3 Server Error",
                          systemImage: "exclamationmark.circle")
                } description: {
                    Text(issue).textSelection(.enabled)
                }
            } else if isRunning {
                ProgressView(progressTitle)
            } else if wasStopped {
                ContentUnavailableView(stoppedTitle, systemImage: "stop.circle")
            } else {
                introduction
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var introduction: some View {
        ContentUnavailableView {
            Label {
                Text(mode == .client ? "iperf3 Speed Test" : "iperf3 Server")
            } icon: {
                Image(systemName: mode == .client ? WorkspaceSection.iperf3.icon : "dot.radiowaves.left.and.right")
                    .font(.system(size: 56))
                    .foregroundStyle(.appAccent)
            }
        } description: {
            if mode == .client {
                Text("Measure TCP or UDP throughput between this Mac and an iperf3 server, with live speeds and transfer statistics.")
            } else {
                Text("Start the server, then connect to this Mac’s IP address and port from an iperf3 client.")
            }
        }
    }

    private var resultsPanel: some View {
        VStack(spacing: 0) {
            if activeTest != nil || isRunning || wasStopped {
                resultsHeader
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    if mode == .client {
                        if let result { summary(result) }
                        if !samples.isEmpty { throughputChart }
                    } else {
                        serverOutput
                    }
                }
                .frame(maxWidth: 820)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var resultsHeader: some View {
        HStack(spacing: 12) {
            if let test = activeTest {
                HStack(spacing: 8) {
                    Text(verbatim: test.endpoint)
                        .monospaced()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(test.endpoint)
                    Text(verbatim: test.transport.rawValue).fixedSize()
                    Text(test.direction.title).fixedSize()
                }
                .textSelection(.enabled)
                .accessibilityElement(children: .combine)
            }
            if isListening && !isStopping {
                Label {
                    Text("Listening for iperf3 Clients")
                } icon: {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.green)
                }
            } else if isRunning {
                ProgressView(progressTitle)
                    .controlSize(.small)
            } else if wasStopped {
                Label(stoppedTitle, systemImage: "stop.circle")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func summary(_ result: Iperf3.Summary) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 16) {
                    throughput("Sender Throughput", statistics: result.sent)
                    throughput("Receiver Throughput", statistics: result.received)
                }
                if let retransmits = result.sent.retransmits {
                    Divider()
                    metric("TCP Retransmissions", retransmits.formatted())
                }
                if let jitter = result.received.jitterMilliseconds,
                   let lostPercent = result.received.lostPercent,
                   let lost = result.received.lostPackets, let packets = result.received.packets {
                    Divider()
                    HStack(alignment: .top, spacing: 16) {
                        let milliseconds = jitter.formatted(.number.precision(.fractionLength(0...3)))
                        let percentage = (lostPercent / 100).formatted(.percent.precision(.fractionLength(0...2)))
                        metric("UDP Jitter", String(localized: "\(milliseconds) ms"))
                        metric("UDP Packet Loss", String(localized: "\(percentage) (\(lost) of \(packets))"))
                    }
                }
            }
            .padding(6)
        } label: {
            Label("Test Results", systemImage: "speedometer")
        }
    }

    private var throughputChart: some View {
        GroupBox {
            let timeLabel = String(localized: "Time (s)")
            let rateLabel = String(localized: "Throughput (Mbps)")
            Chart(samples) { sample in
                LineMark(x: .value(timeLabel, sample.end),
                         y: .value(rateLabel, sample.megabitsPerSecond))
                if samples.count == 1 {
                    PointMark(x: .value(timeLabel, sample.end),
                              y: .value(rateLabel, sample.megabitsPerSecond))
                }
            }
            .chartXAxisLabel("Time (s)")
            .chartYAxisLabel("Throughput (Mbps)")
            .chartXScale(domain: .automatic(includesZero: true))
            .chartYScale(domain: .automatic(includesZero: true))
            .frame(height: 190)
            .padding(6)
        } label: {
            Label("Throughput Over Time", systemImage: "chart.xyaxis.line")
        }
    }

    private var serverOutput: some View {
        GroupBox {
            ScrollView(.horizontal) {
                Text(verbatim: serverLog.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(6)
        } label: {
            Label("Server Output", systemImage: "terminal")
        }
    }

    private func throughput(_ label: LocalizedStringResource, statistics: Iperf3.Statistics) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: formatRate(statistics.bitsPerSecond))
                .font(.title2.weight(.semibold).monospacedDigit())
            Text(verbatim: statistics.bytes.formatted(.byteCount(style: .binary)))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }

    private func metric(_ label: LocalizedStringResource, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }

    private func formatRate(_ bits: Double) -> String {
        let (scaled, unit): (Double, String)
        switch bits {
        case 1_000_000_000...: (scaled, unit) = (bits / 1_000_000_000, "Gbps")
        case 1_000_000...: (scaled, unit) = (bits / 1_000_000, "Mbps")
        case 1_000...: (scaled, unit) = (bits / 1_000, "Kbps")
        default: (scaled, unit) = (bits, "bps")
        }
        return "\(scaled.formatted(.number.precision(.fractionLength(0...2)))) \(unit)"
    }

    private func start() {
        guard !isRunning else { return }
        clearOutput()
        do {
            guard let port = wholeNumber(port, in: 1...65_535) else {
                throw MacTernError(message: String(localized: "Enter a port from 1 to 65535."))
            }
            let request: Iperf3.Request
            switch mode {
            case .client:
                guard let duration = wholeNumber(duration, in: 1...300) else {
                    throw MacTernError(message: String(localized: "Enter a duration from 1 to 300 seconds."))
                }
                guard let streams = wholeNumber(streams, in: 1...128) else {
                    throw MacTernError(message: String(localized: "Enter a stream count from 1 to 128."))
                }
                var bitrate: UInt64?
                if transport == .udp {
                    let input = udpBitrate.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let megabits = try? FloatingPointFormatStyle<Double>.number.parseStrategy.parse(input),
                          let bits = UInt64(exactly: (megabits * 1_000_000).rounded()), bits > 0 else {
                        throw MacTernError(message: String(localized: "Enter a positive UDP bitrate in Mbps per stream."))
                    }
                    bitrate = bits
                }
                let test = Iperf3.Client(host: try Iperf3.address(host), port: port, direction: direction,
                                        duration: duration, streams: streams,
                                        udpBitsPerSecond: bitrate)
                activeTest = test
                request = .client(test)
            case .server:
                let input = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                let address = input.isEmpty ? nil : try Iperf3.address(input)
                request = .server(port: port, bindAddress: address)
            }
            runTask = Task { await run(request) }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func wholeNumber(_ value: String, in range: ClosedRange<Int>) -> Int? {
        guard let number = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              range.contains(number) else { return nil }
        return number
    }

    private func stop() {
        isStopping = true
        runTask?.cancel()
    }

    private func clearOutput() {
        activeTest = nil
        samples = []
        result = nil
        serverLog = []
        issue = nil
        wasStopped = false
    }

    @MainActor private func run(_ request: Iperf3.Request) async {
        defer {
            isListening = false
            isStopping = false
            runTask = nil
        }
        let decoder = JSONDecoder()
        do {
            let output = try await Iperf3.run(request) { line in
                switch request {
                case .client: updateClient(line, decoder: decoder)
                case .server: appendServerLog(line)
                }
            }
            if issue == nil {
                try output.checkStatus()
                if case .client = request, result == nil {
                    issue = String(localized: "iperf3 finished without returning a test result.")
                }
            }
            if issue != nil { result = nil }
        } catch {
            result = nil
            if Task.isCancelled {
                wasStopped = true
                issue = nil
            } else {
                issue = error.localizedDescription
            }
        }
    }

    private func updateClient(_ line: Iperf3.Line, decoder: JSONDecoder) {
        guard case .standardOutput(let text) = line,
              let event = try? decoder.decode(Iperf3.Event.self, from: Data(text.utf8)) else { return }
        switch event {
        case .interval(let sample):
            if !sample.omitted && sample.end > (samples.last?.end ?? 0) { samples.append(sample) }
        case .end(let summary): result = summary
        case .error(let message): issue = message
        case .other: break
        }
    }

    private func appendServerLog(_ line: Iperf3.Line) {
        switch line {
        case .standardOutput(let text):
            if text.hasPrefix("Server listening on ") { isListening = true }
            serverLog.append(text)
        case .standardError(let text):
            serverLog.append(text)
        }
        if serverLog.count > 160 { serverLog.removeFirst(serverLog.count - 160) }
    }
}

import Foundation
import Network

@MainActor
final class TelnetConnection {
    private let connection: NWConnection
    private let connected: @MainActor () -> Void
    private let received: @MainActor ([UInt8]) -> Void
    private let disconnected: @MainActor (String?) -> Void
    private var protocolState: TelnetProtocol
    private var timeout: Task<Void, Never>?
    private var isReady = false
    private var isClosed = false

    init(address: String, port: UInt16, cols: Int, rows: Int, terminalType: TerminalType,
         connected: @escaping @MainActor () -> Void, received: @escaping @MainActor ([UInt8]) -> Void,
         disconnected: @escaping @MainActor (String?) -> Void) {
        self.connected = connected
        self.received = received
        self.disconnected = disconnected
        protocolState = TelnetProtocol(cols: cols, rows: rows, terminalType: terminalType)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(integerLiteral: port),
                                  using: NWParameters(tls: nil, tcp: tcp))
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.handleState(state) }
        }
        connection.start(queue: .main)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.finish(String(localized: "The Telnet connection timed out."))
        }
    }

    deinit { connection.cancel() }

    func write(_ bytes: ArraySlice<UInt8>) {
        guard isReady, !isClosed else { return }
        send(protocolState.encode(bytes))
    }

    func resize(cols: Int, rows: Int) {
        send(protocolState.resize(cols: cols, rows: rows))
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        timeout?.cancel()
        timeout = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func handleState(_ state: NWConnection.State) {
        guard !isClosed else { return }
        switch state {
        case .ready:
            timeout?.cancel()
            timeout = nil
            isReady = true
            connected()
            receive()
        case .waiting(let error), .failed(let error):
            finish(error.localizedDescription)
        case .cancelled:
            finish(nil)
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                if let data {
                    let result = self.protocolState.decode(data)
                    self.send(result.reply)
                    if !result.output.isEmpty { self.received(result.output) }
                }
                if complete || error != nil {
                    self.finish(error?.localizedDescription)
                } else {
                    self.receive()
                }
            }
        }
    }

    private func send(_ bytes: [UInt8]) {
        guard !isClosed, !bytes.isEmpty else { return }
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            if let error { MainActor.assumeIsolated { self?.finish(error.localizedDescription) } }
        })
    }

    private func finish(_ message: String?) {
        guard !isClosed else { return }
        close()
        disconnected(message)
    }
}

private struct TelnetProtocol {
    private enum Command: UInt8 {
        case endSubnegotiation = 240
        case subnegotiation = 250
        case will = 251
        case wont = 252
        case doOption = 253
        case dont = 254
        case iac = 255
    }

    private enum Option: UInt8 {
        case binary = 0
        case echo = 1
        case suppressGoAhead = 3
        case terminalType = 24
        case windowSize = 31
    }

    private enum InputState {
        case data, command, negotiation(Command), subnegotiation, subnegotiationCommand
    }

    private static let localSupported: Set<Option> = [.binary, .suppressGoAhead, .terminalType, .windowSize]
    private static let remoteSupported: Set<Option> = [.binary, .echo, .suppressGoAhead]

    private var state = InputState.data
    private var subnegotiation: [UInt8] = []
    private var localOptions: Set<Option> = []
    private var remoteOptions: Set<Option> = []
    private var followsCarriageReturn = false
    private var columns: UInt16
    private var rows: UInt16
    private let terminalTypeReply: [UInt8]

    init(cols: Int, rows: Int, terminalType: TerminalType) {
        columns = UInt16(clamping: cols)
        self.rows = UInt16(clamping: rows)
        terminalTypeReply = Self.subnegotiation(.terminalType, payload: [0] + terminalType.name.uppercased().utf8)
    }

    mutating func decode(_ data: Data) -> (output: [UInt8], reply: [UInt8]) {
        var output: [UInt8] = []
        output.reserveCapacity(data.count)
        var reply: [UInt8] = []
        for byte in data {
            switch state {
            case .data:
                if byte == Command.iac.rawValue {
                    state = .command
                } else {
                    appendData(byte, to: &output)
                }
            case .command:
                switch Command(rawValue: byte) {
                case .iac:
                    appendData(byte, to: &output)
                    state = .data
                case .subnegotiation:
                    subnegotiation.removeAll(keepingCapacity: true)
                    state = .subnegotiation
                case .will, .wont, .doOption, .dont:
                    if let command = Command(rawValue: byte) { state = .negotiation(command) }
                default:
                    state = .data
                }
            case .negotiation(let command):
                negotiate(command, option: byte, reply: &reply)
                state = .data
            case .subnegotiation:
                if byte == Command.iac.rawValue {
                    state = .subnegotiationCommand
                } else {
                    appendSubnegotiation(byte)
                }
            case .subnegotiationCommand:
                if byte == Command.endSubnegotiation.rawValue {
                    if localOptions.contains(.terminalType), subnegotiation == [Option.terminalType.rawValue, 1] {
                        reply += terminalTypeReply
                    }
                    state = .data
                } else {
                    if byte == Command.iac.rawValue { appendSubnegotiation(byte) }
                    state = .subnegotiation
                }
            }
        }
        return (output, reply)
    }

    func encode(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        if localOptions.contains(.binary) { return Self.escaped(bytes) }

        var nvt: [UInt8] = []
        nvt.reserveCapacity(bytes.count)
        var previousWasCarriageReturn = false
        for byte in bytes {
            // Return sends CR, and pasted text may contain LF or CR LF.
            switch byte {
            case 13: nvt += [13, 10]
            case 10 where !previousWasCarriageReturn: nvt += [13, 10]
            case 10: break
            default: nvt.append(byte)
            }
            previousWasCarriageReturn = byte == 13
        }
        return Self.escaped(nvt)
    }

    mutating func resize(cols: Int, rows: Int) -> [UInt8] {
        let newColumns = UInt16(clamping: cols)
        let newRows = UInt16(clamping: rows)
        guard newColumns != columns || newRows != self.rows else { return [] }
        columns = newColumns
        self.rows = newRows
        return localOptions.contains(.windowSize) ? windowSizeMessage : []
    }

    private mutating func appendData(_ byte: UInt8, to output: inout [UInt8]) {
        let nvt = !remoteOptions.contains(.binary)
        if !(nvt && followsCarriageReturn && byte == 0) { output.append(byte) }
        followsCarriageReturn = nvt && byte == 13
    }

    private mutating func appendSubnegotiation(_ byte: UInt8) {
        // The only subnegotiation we receive is a two-byte TERMINAL-TYPE request.
        if subnegotiation.count < 3 { subnegotiation.append(byte) }
    }

    // The server initiates negotiation. Acknowledge only changes in supported options.
    private mutating func negotiate(_ command: Command, option value: UInt8, reply: inout [UInt8]) {
        let option = Option(rawValue: value)
        let response: Command
        switch command {
        case .doOption:
            if let option, Self.localSupported.contains(option) {
                guard localOptions.insert(option).inserted else { return }
                response = .will
            } else {
                response = .wont
            }
        case .dont:
            guard let option, localOptions.remove(option) != nil else { return }
            response = .wont
        case .will:
            if let option, Self.remoteSupported.contains(option) {
                guard remoteOptions.insert(option).inserted else { return }
                response = .doOption
            } else {
                response = .dont
            }
        case .wont:
            guard let option, remoteOptions.remove(option) != nil else { return }
            response = .dont
        default:
            return
        }
        reply += [Command.iac.rawValue, response.rawValue, value]
        if response == .will, option == .windowSize { reply += windowSizeMessage }
    }

    private var windowSizeMessage: [UInt8] {
        Self.subnegotiation(.windowSize, payload: [
            UInt8(columns >> 8), UInt8(truncatingIfNeeded: columns),
            UInt8(rows >> 8), UInt8(truncatingIfNeeded: rows)
        ])
    }

    private static func subnegotiation(_ option: Option, payload: [UInt8]) -> [UInt8] {
        [Command.iac.rawValue, Command.subnegotiation.rawValue, option.rawValue] + escaped(payload)
            + [Command.iac.rawValue, Command.endSubnegotiation.rawValue]
    }

    private static func escaped(_ bytes: some Collection<UInt8>) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        for byte in bytes {
            result.append(byte)
            if byte == Command.iac.rawValue { result.append(byte) }
        }
        return result
    }
}

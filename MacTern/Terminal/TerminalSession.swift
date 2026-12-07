import AppKit
import Darwin
import Observation
import SwiftTerm
import SwiftUI

@MainActor @Observable
final class TerminalSession: Identifiable {
    struct RemoteProgram {
        let title: String
        let command: String
    }

    enum State {
        case ready, connecting, running, ended

        var isActive: Bool { self == .running }
        var isOpen: Bool { self == .connecting || self == .running }

        var label: String {
            switch self {
            case .ready: String(localized: "Ready")
            case .connecting: String(localized: "Connecting…")
            case .running: String(localized: "Active")
            case .ended: String(localized: "Closed")
            }
        }
    }

    let id = UUID()
    private(set) var host: HostProfile
    private(set) var state = State.ready {
        didSet {
            if state.isActive != oldValue.isActive { onActivityChange() }
        }
    }
    private(set) var title: String
    private(set) var message: String?
    private(set) var view: any TerminalRenderingView
    var usesMosh: Bool { host.kind == .ssh && host.sshTerminalTransport == .mosh && remoteProgram == nil }

    @ObservationIgnored private var callbacks: TerminalCallbacks?
    @ObservationIgnored private var serial: SerialPort?
    @ObservationIgnored private var telnet: TelnetConnection?
    @ObservationIgnored private var moshStartup: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let ssh: OpenSSH
    @ObservationIgnored private let remoteProgram: RemoteProgram?
    @ObservationIgnored private let onActivityChange: () -> Void
    @ObservationIgnored private var encoding: TerminalEncoding
    @ObservationIgnored private var terminalType: TerminalType
    @ObservationIgnored private var consoleDecoder: TerminalTranscoder?

    init(host: HostProfile, ssh: OpenSSH, theme: TerminalTheme, font: TerminalFontPreferences,
         cursor: TerminalCursorPreferences, encoding: TerminalEncoding, terminalType: TerminalType,
         backspaceSendsControlH: Bool, renderingMode: RenderingMode,
         remoteProgram: RemoteProgram? = nil, onActivityChange: @escaping () -> Void) {
        self.host = host
        self.ssh = ssh
        self.remoteProgram = remoteProgram
        self.onActivityChange = onActivityChange
        self.encoding = encoding
        self.terminalType = terminalType
        title = remoteProgram?.title ?? (host.kind == .local ? String(localized: "Shell") : host.name)
        view = Self.makeView(for: host, theme: theme, font: font, cursor: cursor,
                             backspaceSendsControlH: backspaceSendsControlH, renderingMode: renderingMode)
    }

    func start() {
        guard state == .ready else { return }
        message = nil
        if let issue = host.validationMessage {
            finish(issue)
            return
        }
        let token = generation
        let callbacks = TerminalCallbacks(
            renamed: { [weak self] title in
                guard let self, self.generation == token, self.host.kind == .local else { return }
                let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { self.title = String(name.prefix(72)) }
            },
            ended: { [weak self] detail in
                guard let self, self.generation == token else { return }
                self.finish(detail)
            },
            input: { [weak self] bytes in
                guard let self, self.generation == token else { return }
                self.serial?.write(Data(bytes))
                self.telnet?.write(bytes)
            },
            resized: { [weak self] cols, rows in
                guard let self, self.generation == token else { return }
                self.telnet?.resize(cols: cols, rows: rows)
            }
        )
        self.callbacks = callbacks
        view.terminalDelegate = callbacks
        let sessionEncoding = usesMosh ? .utf8 : encoding
        let outputDecoder = TerminalTranscoder(encoding: sessionEncoding, direction: .output)
        if let encoder = TerminalTranscoder(encoding: sessionEncoding, direction: .input) {
            view.inputTextEncoder = { text in Array(encoder.convert(Array(text.utf8)[...])) }
        }

        if let terminal = view as? ProcessTerminalView {
            terminal.outputDecoder = outputDecoder
        } else {
            consoleDecoder = outputDecoder
        }

        if host.kind == .telnet {
            state = .connecting
            let size = view.getTerminal().getDims()
            telnet = TelnetConnection(
                address: host.address, port: UInt16(host.telnetPort), cols: size.cols, rows: size.rows,
                terminalType: terminalType,
                connected: { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.state = .running
                },
                received: { [weak self] bytes in
                    guard let self, self.generation == token else { return }
                    self.feed(bytes[...])
                },
                disconnected: callbacks.ended
            )
            return
        }

        if let terminal = view as? ProcessTerminalView {
            terminal.processDelegate = callbacks
            if host.kind == .local {
                let accountShell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
                let shell = ProcessInfo.processInfo.environment["SHELL"] ?? accountShell ?? "/bin/zsh"
                let path = FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh"
                terminal.startProcess(executable: path, args: ["-l"], environment: childEnvironment.environmentEntries,
                                      currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
                if terminal.process.running {
                    state = .running
                } else {
                    finish(String(localized: "Could not start the terminal process."))
                }
            } else if usesMosh {
                startMosh(terminal, token: token)
            } else {
                startSSH(terminal)
            }
            return
        }

        do {
            serial = try SerialPort(
                settings: host.serial,
                received: { [weak self] data in
                    DispatchQueue.main.async {
                        guard let self, self.generation == token else { return }
                        self.feed(Array(data)[...])
                    }
                },
                disconnected: { [weak self] detail in
                    DispatchQueue.main.async {
                        guard let self, self.generation == token else { return }
                        self.finish(detail)
                    }
                }
            )
            state = .running
        } catch {
            finish(error.localizedDescription)
        }
    }

    private func feed(_ bytes: ArraySlice<UInt8>) {
        let decoded = consoleDecoder?.convert(bytes) ?? bytes
        if !decoded.isEmpty { view.feed(byteArray: decoded) }
    }

    private func startSSH(_ terminal: LocalProcessTerminalView) {
        do {
            let invocation = try ssh.terminalInvocation(for: host, command: remoteProgram?.command)
            let environment = invocation.environment(childEnvironment)
            terminal.startProcess(executable: invocation.executable, args: invocation.arguments,
                                  environment: environment.environmentEntries)
            if terminal.process.running {
                state = .running
            } else {
                finish(String(localized: "Could not start the terminal process."))
            }
        } catch {
            finish(error.localizedDescription)
        }
    }

    private func startMosh(_ terminal: LocalProcessTerminalView, token: UUID) {
        state = .connecting
        moshStartup = Task { [weak self, weak terminal, host, ssh] in
            do {
                let invocation = try await MoshInvocation.prepare(for: host, via: ssh)
                guard let self, let terminal, generation == token, !Task.isCancelled else { return }
                moshStartup = nil
                terminal.startProcess(executable: invocation.executable, args: invocation.arguments,
                                      environment: invocation.environment(childEnvironment).environmentEntries)
                if terminal.process.running {
                    state = .running
                } else {
                    finish(String(localized: "Could not start the terminal process."))
                }
            } catch {
                guard let self, generation == token, !Task.isCancelled else { return }
                moshStartup = nil
                finish(error.localizedDescription)
            }
        }
    }

    func reconnect(to profile: HostProfile, theme: TerminalTheme, font: TerminalFontPreferences,
                   cursor: TerminalCursorPreferences, encoding: TerminalEncoding, terminalType: TerminalType,
                   backspaceSendsControlH: Bool, renderingMode: RenderingMode) {
        stop()
        host = profile
        self.encoding = encoding
        self.terminalType = terminalType
        title = remoteProgram?.title ?? (host.kind == .local ? String(localized: "Shell") : host.name)
        view = Self.makeView(for: host, theme: theme, font: font, cursor: cursor,
                             backspaceSendsControlH: backspaceSendsControlH, renderingMode: renderingMode)
        message = nil
        state = .ready
        start()
    }

    func stop() {
        generation = UUID()
        moshStartup?.cancel()
        moshStartup = nil
        if let terminal = view as? LocalProcessTerminalView { terminal.terminate() }
        serial?.close()
        serial = nil
        telnet?.close()
        telnet = nil
        callbacks = nil
        consoleDecoder = nil
        state = .ended
    }

    private func finish(_ detail: String?) {
        if let tail = consoleDecoder?.finish(), !tail.isEmpty { view.feed(byteArray: tail) }
        serial?.close()
        serial = nil
        telnet?.close()
        telnet = nil
        message = detail
        state = .ended
    }

    private var childEnvironment: [String: String] {
        var variables = ProcessInfo.processInfo.environment
        variables["TERM"] = terminalType.name
        variables["COLORTERM"] = terminalType == .default ? "truecolor" : nil
        if variables["LANG"] == nil { variables["LANG"] = "en_US.UTF-8" }
        if host.kind == .local, let locale = encoding.localCharacterLocale {
            variables["LC_ALL"] = nil
            variables["LC_CTYPE"] = locale
        }
        if variables["PATH"] == nil { variables["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin" }
        return variables
    }

    private static func makeView(for host: HostProfile, theme: TerminalTheme, font: TerminalFontPreferences,
                                 cursor: TerminalCursorPreferences, backspaceSendsControlH: Bool,
                                 renderingMode: RenderingMode) -> any TerminalRenderingView {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        let view: any TerminalRenderingView
        switch host.kind {
        case .local, .ssh: view = ProcessTerminalView(frame: frame)
        case .serial, .telnet: view = ConsoleTerminalView(frame: frame)
        }
        view.scrollerStyle = .legacy
        view.backspaceSendsControlH = backspaceSendsControlH
        font.apply(to: view)
        theme.apply(to: view)
        cursor.apply(to: view)
        view.renderingMode = renderingMode
        return view
    }
}

private extension Dictionary where Key == String, Value == String {
    var environmentEntries: [String] { map { "\($0.key)=\($0.value)" } }
}

private final class TerminalCallbacks: LocalProcessTerminalViewDelegate, TerminalViewDelegate {
    let renamed: @MainActor (String) -> Void
    let ended: @MainActor (String?) -> Void
    let input: @MainActor (ArraySlice<UInt8>) -> Void
    let resized: @MainActor (Int, Int) -> Void

    init(renamed: @escaping @MainActor (String) -> Void, ended: @escaping @MainActor (String?) -> Void,
         input: @escaping @MainActor (ArraySlice<UInt8>) -> Void, resized: @escaping @MainActor (Int, Int) -> Void) {
        self.renamed = renamed
        self.ended = ended
        self.input = input
        self.resized = resized
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if let terminal = source as? LocalProcessTerminalView {
            terminal.sizeChanged(source: source, newCols: newCols, newRows: newRows)
        } else {
            DispatchQueue.main.async { self.resized(newCols, newRows) }
        }
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { setTerminalTitle(source: source as TerminalView, title: title) }

    func setTerminalTitle(source: TerminalView, title: String) {
        DispatchQueue.main.async { self.renamed(title) }
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        let detail = exitCode.flatMap { $0 == 0 ? nil : String(localized: "The process exited with status \($0).") }
        DispatchQueue.main.async { self.ended(detail) }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let terminal = source as? LocalProcessTerminalView {
            terminal.send(source: source, data: data)
            return
        }
        DispatchQueue.main.async { self.input(data) }
    }

    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return }
        NSWorkspace.shared.open(url)
    }

    // Escape sequences from a connected host must not read or replace the local pasteboard.
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
}

struct TerminalSurface: NSViewRepresentable {
    let terminal: TerminalView
    let backgroundOpacity: CGFloat
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> TerminalView {
        // Keep the native drawing layers and the SwiftUI margin on the same curve.
        terminal.layer?.cornerRadius = cornerRadius
        terminal.layer?.cornerCurve = .circular
        terminal.layer?.masksToBounds = true
        return terminal
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        if abs(nsView.backgroundOpacity - backgroundOpacity) > 0.001 {
            nsView.backgroundOpacity = backgroundOpacity
        }
    }
}

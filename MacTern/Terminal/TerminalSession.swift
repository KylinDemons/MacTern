import AppKit
import Darwin
import Observation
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
    private(set) var view: GhosttyTerminalView?
    var usesMosh: Bool { host.kind == .ssh && host.sshTerminalTransport == .mosh && remoteProgram == nil }

    @ObservationIgnored private var pty: TerminalPTY?
    @ObservationIgnored private var serial: SerialPort?
    @ObservationIgnored private var telnet: TelnetConnection?
    @ObservationIgnored private var moshStartup: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let ssh: OpenSSH
    @ObservationIgnored private let remoteProgram: RemoteProgram?
    @ObservationIgnored private let onActivityChange: () -> Void
    @ObservationIgnored private var encoding: TerminalEncoding
    @ObservationIgnored private var terminalType: TerminalType
    @ObservationIgnored private var outputDecoder: TerminalTranscoder?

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
        view = Self.makeView(theme: theme, font: font, cursor: cursor,
                             backspaceSendsControlH: backspaceSendsControlH, renderingMode: renderingMode)
    }

    func start() {
        guard state == .ready else { return }
        message = nil
        guard let view else {
            finish(String(localized: "Could not initialize the terminal."))
            return
        }
        if let issue = host.validationMessage {
            finish(issue)
            return
        }
        let token = generation
        view.callbacks = TerminalViewCallbacks(
            send: { [weak self] bytes in
                guard let self, self.generation == token else { return }
                self.pty?.send(bytes)
                self.serial?.write(Data(bytes))
                self.telnet?.write(bytes)
            },
            resize: { [weak self] size in
                guard let self, self.generation == token else { return }
                self.pty?.resize(size)
                self.telnet?.resize(cols: size.columns, rows: size.rows)
            },
            title: { [weak self] title in
                guard let self, self.generation == token, self.host.kind == .local else { return }
                let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { self.title = String(name.prefix(72)) }
            },
            redrawAfterClear: { [weak self] in self?.pty?.running == true }
        )
        let sessionEncoding = usesMosh ? .utf8 : encoding
        outputDecoder = TerminalTranscoder(encoding: sessionEncoding, direction: .output)
        if let encoder = TerminalTranscoder(encoding: sessionEncoding, direction: .input) {
            view.inputTextEncoder = { text in Array(encoder.convert(Array(text.utf8)[...])) }
        }

        if host.kind == .telnet {
            state = .connecting
            let size = view.gridSize
            telnet = TelnetConnection(
                address: host.address, port: UInt16(host.telnetPort), cols: size.columns, rows: size.rows,
                terminalType: terminalType,
                connected: { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.state = .running
                },
                received: { [weak self] bytes in
                    guard let self, self.generation == token else { return }
                    self.feed(bytes[...])
                },
                disconnected: { [weak self] detail in
                    guard let self, self.generation == token else { return }
                    self.finish(detail)
                }
            )
            return
        }

        if host.kind == .local || host.kind == .ssh {
            let transport = TerminalPTY(size: view.gridSize, receive: { [weak self] bytes in
                guard let self, self.generation == token else { return }
                self.feed(bytes)
            }, exited: { [weak self] code in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.state.isOpen else { return }
                    let detail = code.flatMap {
                        $0 == 0 ? nil : String(localized: "The process exited with status \($0).")
                    }
                    self.finish(detail)
                }
            })
            pty = transport
            if host.kind == .local {
                let accountShell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
                let shell = ProcessInfo.processInfo.environment["SHELL"] ?? accountShell ?? "/bin/zsh"
                let path = FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh"
                startProcess(transport, executable: path, arguments: ["-l"], environment: childEnvironment,
                             directory: FileManager.default.homeDirectoryForCurrentUser.path)
            } else if usesMosh {
                startMosh(transport, token: token)
            } else {
                startSSH(transport)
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
        let decoded = outputDecoder?.convert(bytes) ?? bytes
        if !decoded.isEmpty { view?.receive(decoded) }
    }

    private func startProcess(_ transport: TerminalPTY, executable: String, arguments: [String],
                              environment: [String: String], directory: String? = nil) {
        transport.start(executable: executable, arguments: arguments, environment: environment.environmentEntries,
                        directory: directory)
        if transport.running {
            state = .running
        } else {
            finish(String(localized: "Could not start the terminal process."))
        }
    }

    private func startSSH(_ transport: TerminalPTY) {
        do {
            let invocation = try ssh.terminalInvocation(for: host, command: remoteProgram?.command)
            startProcess(transport, executable: invocation.executable, arguments: invocation.arguments,
                         environment: invocation.environment(childEnvironment))
        } catch {
            finish(error.localizedDescription)
        }
    }

    private func startMosh(_ transport: TerminalPTY, token: UUID) {
        state = .connecting
        moshStartup = Task { [weak self, weak transport, host, ssh] in
            do {
                let invocation = try await MoshInvocation.prepare(for: host, via: ssh)
                guard let self, let transport, generation == token, !Task.isCancelled else { return }
                moshStartup = nil
                startProcess(transport, executable: invocation.executable, arguments: invocation.arguments,
                             environment: invocation.environment(childEnvironment))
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
        view = Self.makeView(theme: theme, font: font, cursor: cursor,
                             backspaceSendsControlH: backspaceSendsControlH, renderingMode: renderingMode)
        message = nil
        state = .ready
        start()
    }

    func stop() {
        generation = UUID()
        moshStartup?.cancel()
        moshStartup = nil
        pty?.stop()
        pty = nil
        serial?.close()
        serial = nil
        telnet?.close()
        telnet = nil
        view?.callbacks = nil
        outputDecoder = nil
        state = .ended
    }

    private func finish(_ detail: String?) {
        if let tail = outputDecoder?.finish(), !tail.isEmpty { view?.receive(tail) }
        outputDecoder = nil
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

    private static func makeView(theme: TerminalTheme, font: TerminalFontPreferences, cursor: TerminalCursorPreferences,
                                 backspaceSendsControlH: Bool, renderingMode: RenderingMode) -> GhosttyTerminalView? {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        guard let view = GhosttyTerminalView(terminalFrame: frame) else { return nil }
        view.backspaceSendsControlH = backspaceSendsControlH
        view.applyFont(font)
        view.applyTheme(theme)
        view.applyCursor(cursor)
        view.renderingMode = renderingMode
        return view
    }
}

private extension Dictionary where Key == String, Value == String {
    var environmentEntries: [String] { map { "\($0.key)=\($0.value)" } }
}

struct TerminalSurface: NSViewRepresentable {
    let terminal: GhosttyTerminalView
    let backgroundOpacity: CGFloat
    let cornerRadius: CGFloat
    var focusesOnMount = false

    func makeNSView(context: Context) -> NSView {
        // SwiftUI owns the container. The session owns its renderer and can move it to a different window.
        let container = Container(terminal: terminal, focusesOnMount: focusesOnMount)
        terminal.removeFromSuperview()
        terminal.frame = container.bounds
        terminal.autoresizingMask = [.width, .height]
        container.addSubview(terminal)
        // Keep the native drawing layers and the SwiftUI margin on the same curve.
        terminal.layer?.cornerRadius = cornerRadius
        terminal.layer?.cornerCurve = .circular
        terminal.layer?.masksToBounds = true
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard terminal.superview === nsView else { return }
        if abs(terminal.backgroundOpacity - backgroundOpacity) > 0.001 {
            terminal.backgroundOpacity = backgroundOpacity
        }
    }

    private final class Container: NSView {
        private weak var terminal: GhosttyTerminalView?
        private let focusesOnMount: Bool

        init(terminal: GhosttyTerminalView, focusesOnMount: Bool) {
            self.terminal = terminal
            self.focusesOnMount = focusesOnMount
            super.init(frame: NSRect(origin: .zero, size: terminal.bounds.size))
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard focusesOnMount, let terminal, let window else { return }
            window.initialFirstResponder = terminal
            DispatchQueue.main.async { [weak self, weak window, weak terminal] in
                guard let self, let window, let terminal,
                      self.window === window, terminal.superview === self else { return }
                window.makeFirstResponder(terminal)
            }
        }
    }
}

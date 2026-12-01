import AppKit
import Darwin
import Observation
import SwiftTerm
import SwiftUI

@MainActor @Observable
final class TerminalSession: Identifiable {
    enum State {
        case ready, connecting, running, ended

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
    private(set) var state = State.ready
    private(set) var title: String
    private(set) var message: String?
    private(set) var view: TerminalView

    @ObservationIgnored private var callbacks: TerminalCallbacks?
    @ObservationIgnored private var serial: SerialPort?
    @ObservationIgnored private var telnet: TelnetConnection?
    @ObservationIgnored private var sshInvocation: SSHInvocation?
    @ObservationIgnored private var x11Preparation: Task<Void, Never>?
    @ObservationIgnored private var x11Display: X11Display?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let ssh: OpenSSH

    init(host: HostProfile, ssh: OpenSSH, theme: TerminalTheme, font: TerminalFontPreferences) {
        self.host = host
        self.ssh = ssh
        title = host.kind == .local ? String(localized: "Shell") : host.name
        view = Self.makeView(for: host, theme: theme, font: font)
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

        if host.kind == .telnet {
            state = .connecting
            let size = view.getTerminal().getDims()
            telnet = TelnetConnection(
                address: host.address, port: UInt16(host.telnetPort), cols: size.cols, rows: size.rows,
                connected: { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.state = .running
                },
                received: { [weak self] bytes in
                    guard let self, self.generation == token else { return }
                    self.view.feed(byteArray: bytes[...])
                },
                disconnected: callbacks.ended
            )
            return
        }

        state = .running
        if let terminal = view as? LocalProcessTerminalView {
            terminal.processDelegate = callbacks
            if host.kind == .local {
                let accountShell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
                let shell = ProcessInfo.processInfo.environment["SHELL"] ?? accountShell ?? "/bin/zsh"
                let path = FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh"
                terminal.startProcess(executable: path, args: ["-l"], environment: Self.childEnvironment.environmentEntries,
                                      currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
                if !terminal.process.running { finish(String(localized: "Could not start the terminal process.")) }
            } else if host.sshX11Mode != nil {
                state = .connecting
                let display: X11Display
                do { display = try X11Display(hostName: host.name) }
                catch { finish(error.localizedDescription); return }
                x11Display = display
                display.onFailure = { [weak self] issue in
                    guard let self, self.generation == token else { return }
                    self.message = issue
                }
                x11Preparation = Task { [weak self] in
                    let result: Result<X11DisplayConfiguration, Error>
                    do { result = .success(try await display.start()) }
                    catch { result = .failure(error) }
                    guard let self, self.generation == token else { return }
                    self.x11Preparation = nil
                    switch result {
                    case .success(let display): self.startSSH(terminal, x11Display: display)
                    case .failure(let error): self.finish(error.localizedDescription)
                    }
                }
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
                        self.view.feed(byteArray: Array(data)[...])
                    }
                },
                disconnected: { [weak self] detail in
                    DispatchQueue.main.async {
                        guard let self, self.generation == token else { return }
                        self.finish(detail)
                    }
                }
            )
        } catch {
            finish(error.localizedDescription)
        }
    }

    private func startSSH(_ terminal: LocalProcessTerminalView, x11Display: X11DisplayConfiguration? = nil) {
        do {
            let invocation = try ssh.terminalInvocation(for: host, x11Display: x11Display)
            sshInvocation = invocation
            let environment = invocation.environment(Self.childEnvironment)
            terminal.startProcess(executable: OpenSSH.executable, args: invocation.arguments,
                                  environment: environment.environmentEntries)
            if terminal.process.running {
                invocation.startPasswordPrompts(for: terminal.process.shellPid)
                state = .running
            } else {
                finish(String(localized: "Could not start the terminal process."))
            }
        } catch {
            finish(error.localizedDescription)
        }
    }

    func reconnect(to profile: HostProfile, theme: TerminalTheme, font: TerminalFontPreferences) {
        stop()
        host = profile
        title = host.kind == .local ? String(localized: "Shell") : host.name
        view = Self.makeView(for: host, theme: theme, font: font)
        message = nil
        state = .ready
        start()
    }

    func stop() {
        generation = UUID()
        x11Preparation?.cancel()
        x11Preparation = nil
        x11Display?.stop()
        x11Display = nil
        if let terminal = view as? LocalProcessTerminalView { terminal.terminate() }
        sshInvocation = nil
        serial?.close()
        serial = nil
        telnet?.close()
        telnet = nil
        callbacks = nil
        state = .ended
    }

    private func finish(_ detail: String?) {
        sshInvocation = nil
        x11Display?.stop()
        x11Display = nil
        serial?.close()
        serial = nil
        telnet?.close()
        telnet = nil
        message = detail
        state = .ended
    }

    private static var childEnvironment: [String: String] {
        var variables = ProcessInfo.processInfo.environment
        variables["TERM"] = "xterm-256color"
        variables["COLORTERM"] = "truecolor"
        if variables["LANG"] == nil { variables["LANG"] = "en_US.UTF-8" }
        if variables["PATH"] == nil { variables["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin" }
        return variables
    }

    private static func makeView(for host: HostProfile, theme: TerminalTheme, font: TerminalFontPreferences) -> TerminalView {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        let view: TerminalView
        switch host.kind {
        case .local, .ssh: view = ProcessTerminalView(frame: frame)
        case .serial, .telnet: view = ConsoleTerminalView(frame: frame)
        }
        view.scrollerStyle = .legacy
        font.apply(to: view)
        theme.apply(to: view)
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

    func makeNSView(context: Context) -> TerminalView {
        terminal
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        if abs(nsView.backgroundOpacity - backgroundOpacity) > 0.001 {
            nsView.backgroundOpacity = backgroundOpacity
        }
    }
}

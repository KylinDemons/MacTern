import AppKit
import Darwin
import Observation
import SwiftTerm
import SwiftUI

@MainActor @Observable
final class TerminalSession: Identifiable {
    static let backgroundColor = NSColor(srgbRed: 0.067, green: 0.078, blue: 0.097, alpha: 1)

    enum State {
        case ready, running, ended

        var label: String {
            switch self {
            case .ready: String(localized: "Ready")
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
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let ssh: OpenSSH

    init(host: HostProfile, ssh: OpenSSH) {
        self.host = host
        self.ssh = ssh
        title = host.kind == .local ? String(localized: "Shell") : host.name
        view = Self.makeView(for: host)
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
            input: { [weak self] bytes in self?.serial?.write(Data(bytes)) }
        )
        self.callbacks = callbacks
        state = .running

        view.terminalDelegate = callbacks
        if let terminal = view as? LocalProcessTerminalView {
            terminal.processDelegate = callbacks
            let environment = Self.childEnvironment
            if host.kind == .local {
                let accountShell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
                let shell = ProcessInfo.processInfo.environment["SHELL"] ?? accountShell ?? "/bin/zsh"
                let path = FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh"
                terminal.startProcess(executable: path, args: ["-l"], environment: environment,
                                      currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
            } else {
                terminal.startProcess(executable: OpenSSH.executable, args: ssh.terminalArguments(for: host),
                                      environment: environment)
            }
            if !terminal.process.running { finish(String(localized: "Could not start the terminal process.")) }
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

    func reconnect(to profile: HostProfile) {
        stop()
        host = profile
        title = host.kind == .local ? String(localized: "Shell") : host.name
        view = Self.makeView(for: host)
        message = nil
        state = .ready
        start()
    }

    func stop() {
        generation = UUID()
        if let terminal = view as? LocalProcessTerminalView { terminal.terminate() }
        serial?.close()
        serial = nil
        callbacks = nil
        state = .ended
    }

    private func finish(_ detail: String?) {
        serial?.close()
        serial = nil
        message = detail
        state = .ended
    }

    private static var childEnvironment: [String] {
        var variables = ProcessInfo.processInfo.environment
        variables["TERM"] = "xterm-256color"
        variables["COLORTERM"] = "truecolor"
        if variables["LANG"] == nil { variables["LANG"] = "en_US.UTF-8" }
        if variables["PATH"] == nil { variables["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin" }
        return variables.map { "\($0.key)=\($0.value)" }
    }

    private static func makeView(for host: HostProfile) -> TerminalView {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        let view: TerminalView = host.kind == .serial
            ? ConsoleTerminalView(frame: frame)
            : ProcessTerminalView(frame: frame)
        view.nativeBackgroundColor = backgroundColor
        view.nativeForegroundColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.94, alpha: 1)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        return view
    }
}

private final class TerminalCallbacks: LocalProcessTerminalViewDelegate, TerminalViewDelegate {
    let renamed: @MainActor (String) -> Void
    let ended: @MainActor (String?) -> Void
    let input: @MainActor (ArraySlice<UInt8>) -> Void

    init(renamed: @escaping @MainActor (String) -> Void, ended: @escaping @MainActor (String?) -> Void,
         input: @escaping @MainActor (ArraySlice<UInt8>) -> Void) {
        self.renamed = renamed
        self.ended = ended
        self.input = input
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        (source as? LocalProcessTerminalView)?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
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

    func makeNSView(context: Context) -> TerminalView {
        DispatchQueue.main.async { terminal.window?.makeFirstResponder(terminal) }
        return terminal
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {}
}

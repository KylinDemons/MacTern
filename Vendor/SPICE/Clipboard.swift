import AppKit
import CocoaSpiceNoUsb

final class ConsoleClipboard: NSObject, CSPasteboardDelegate {
    private let lock = NSLock()
    private var text: String?
    private var active = false
    private var generation = 0
    private let pasteboard = NSPasteboard.general
    private weak var session: CSSession?
    private var timer: Timer?
    private var lastChangeCount: Int?
    private static let maximumBytes = 1_048_576

    func start(session: CSSession) {
        guard timer == nil else { return }
        self.session = session
        lock.withLock { active = true }
        session.pasteboardDelegate = self
        session.shareClipboard = true
        poll()
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        lock.withLock {
            active = false
            generation += 1
            text = nil
        }
        session?.shareClipboard = false
        session?.pasteboardDelegate = nil
        session = nil
        timer?.invalidate()
        timer = nil
        lastChangeCount = nil
    }

    private func poll() {
        guard let session, lastChangeCount != pasteboard.changeCount else { return }
        lastChangeCount = pasteboard.changeCount
        let current = pasteboard.string(forType: .string).flatMap { $0.utf8.count <= Self.maximumBytes ? $0 : nil }
        lock.withLock { text = current }
        NotificationCenter.default.post(name: current == nil ? .csPasteboardRemoved : .csPasteboardChanged, object: session)
    }

    func canReadItem(for type: CSPasteboardType) -> Bool { type == .string && string() != nil }
    func data(for type: CSPasteboardType) -> Data? { type == .string ? string().map { Data($0.utf8) } : nil }
    func string() -> String? { lock.withLock { text } }
    func clearContents() {}

    func setData(_ data: Data, for type: CSPasteboardType) {
        guard type == .string, data.count <= Self.maximumBytes else { return }
        setString(String(data: data, encoding: .utf8))
    }

    func setString(_ value: String?) {
        guard let value, value.utf8.count <= Self.maximumBytes,
              let generation = lock.withLock({ active ? self.generation : nil }) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.active && self.generation == generation }) else { return }
            self.pasteboard.clearContents()
            self.pasteboard.setString(value, forType: .string)
            self.lastChangeCount = self.pasteboard.changeCount
            self.lock.withLock { self.text = value }
        }
    }
}

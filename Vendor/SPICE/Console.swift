import AppKit
import AVFoundation
@preconcurrency import CocoaSpiceNoUsb
import DisplayScale
import OSLog
import SpiceInputMap
import UniformTypeIdentifiers
import VVConfig

@_cdecl("MacTernOpenSPICEConsole")
@MainActor
public func MacTernOpenSPICEConsole(_ path: UnsafePointer<CChar>) {
    Console.open(URL(fileURLWithPath: String(cString: path)))
}

@_cdecl("MacTernShowSPICEConsole")
@MainActor
public func MacTernShowSPICEConsole() {
    _ = Console.present()
}

@_cdecl("MacTernCloseSPICEConsoles")
@MainActor
public func MacTernCloseSPICEConsoles() {
    Console.closeAll()
}

private final class Console: NSWindowController, NSWindowDelegate, CSConnectionDelegate {
    private static let log = Logger(subsystem: "com.mactern.MacTern", category: "SPICE")
    @MainActor private static var windows = [UUID: Console]()

    private let id = UUID()
    private var connection: CSConnection?
    private let display = SpiceDisplayView()
    private let form = ConnectionForm()
    private let clipboard = ConsoleClipboard()
    private var clipboardEnabled = false
    private var microphoneEnabled = false
    private var askingForMicrophone = false
    private var agentConnected = false
    private var folderSharingAvailable = false
    private var sharedFolder: URL?
    private var updatingFolder = false
    private var sendingFiles = false
    private var transferResult: String?
    private var manualEndpoint: String?
    private var closed = false
    private var zoomPercent: Int?
    private static let zoomSteps = [25, 50, 75, 100, 125, 150, 200, 300, 400]
    private static let keyboardItem = NSToolbarItem.Identifier("spice.sendKeys")
    private static let viewItem = NSToolbarItem.Identifier("spice.view")
    private static let fullscreenItem = NSToolbarItem.Identifier("spice.fullscreen")
    private static let filesItem = NSToolbarItem.Identifier("spice.files")
    private static let mediaItem = NSToolbarItem.Identifier("spice.media")

    @MainActor static func open(_ file: URL) {
        present().connect(file)
    }

    @MainActor static func present() -> Console {
        let console = Console()
        windows[console.id] = console
        console.showWindow(nil)
        console.window?.makeKeyAndOrderFront(nil)
        return console
    }

    @MainActor private func connect(_ file: URL) {
        let invalidFile = String(localized: "Open a Proxmox SPICE .vv file with a proxy, TLS certificate, and connection ticket.")
        do {
            let config = try VVConfig(contentsOf: file)
            let options = try SpiceConnectionParameters(from: config)
            guard let port = options.tlsPort, (1...65535).contains(port),
                  let ticket = options.password, !ticket.isEmpty,
                  let proxy = options.proxy, let endpoint = URLComponents(string: proxy),
                  endpoint.scheme == "http", endpoint.host?.isEmpty == false,
                  endpoint.user == nil, endpoint.password == nil,
                  endpoint.path.isEmpty, endpoint.query == nil, endpoint.fragment == nil,
                  endpoint.port.map({ (1...65535).contains($0) }) == true,
                  let ca = options.caPEM, !ca.isEmpty,
                  let subject = options.certSubject, !subject.isEmpty,
                  [options.host, ticket, proxy, ca, subject].allSatisfy({ !$0.utf8.contains(0) }) else {
                form.showStatus(invalidFile)
                return
            }
            let title = options.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            start(title: title.isEmpty ? String(localized: "SPICE Console") : title) {
                let connection = CSConnection(host: options.host, tlsPort: String(port), serverPublicKey: Data())
                connection.setProxy(proxy, ca: ca, certSubject: subject)
                connection.password = ticket
                return connection
            }
            if connection != nil, options.fullscreen, window?.styleMask.contains(.fullScreen) == false { window?.toggleFullScreen(nil) }
        } catch {
            form.showStatus(invalidFile)
        }
    }

    @MainActor private func connect(address: String, password: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = URLComponents(string: address), endpoint.scheme?.lowercased() == "spice",
              let host = endpoint.host, !host.isEmpty, let port = endpoint.port, (1...65535).contains(port),
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              endpoint.path.isEmpty || endpoint.path == "/", !host.utf8.contains(0), !password.utf8.contains(0) else {
            form.showStatus(String(localized: "Enter a SPICE address with a port, such as spice://host.example.org:5900."))
            return
        }
        let socketHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        start(title: host, endpoint: address) {
            let connection = CSConnection(host: socketHost, port: String(port))
            if !password.isEmpty { connection.password = password }
            return connection
        }
    }

    @MainActor private func start(title: String, endpoint: String? = nil, makeConnection: () -> CSConnection) {
        stopSession()
        let main = CSMain.shared
        guard main.running || main.spiceStart() else {
            form.showStatus(String(localized: "The SPICE worker could not start."))
            return
        }
        let connection = makeConnection()
        connection.delegate = self
        connection.audioEnabled = true
        connection.session.shareClipboard = false
        self.connection = connection
        manualEndpoint = endpoint
        window?.title = title
        form.showStatus(String(localized: "Connecting to SPICE…"), connecting: true)
        if !connection.connect() { connectionFailed(String(localized: "The SPICE connection could not start.")) }
    }

    @MainActor static func closeAll() {
        for console in Array(windows.values) { console.close() }
    }

    @MainActor private init() {
        let frame = NSRect(x: 0, y: 0, width: 850, height: 580)
        let window = ConsoleWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
        super.init(window: window)
        window.contentMinSize = NSSize(width: 420, height: 340)
        window.title = String(localized: "SPICE Console")
        window.contentMinSize = CGSize(width: 420, height: 340)
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        window.onShortcut = { [weak self] in self?.handleShortcut($0) ?? false }
        let toolbar = NSToolbar(identifier: "MacTernSPICEConsole")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.center()

        let content = NSView(frame: frame)
        display.frame = content.bounds
        display.autoresizingMask = [.width, .height]
        display.isHidden = true
        content.addSubview(display)
        display.canDropFiles = { [weak self] in self?.canSendFiles == true }
        display.onDropFiles = { [weak self] in self?.sendFiles($0) == true }
        form.frame = content.bounds
        form.autoresizingMask = [.width, .height]
        form.onOpenFile = { [weak self] in self?.chooseFile() }
        form.onConnect = { [weak self] in self?.connect(address: $0, password: $1) }
        content.addSubview(form)
        window.contentView = content
        window.initialFirstResponder = form.address
        NotificationCenter.default.addObserver(self, selector: #selector(appActivationChanged(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appActivationChanged(_:)), name: NSApplication.didResignActiveNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    @MainActor private func chooseFile() {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "vv") ?? UTType(importedAs: "org.spice-space.vv")]
        panel.identifier = NSUserInterfaceItemIdentifier("SPICEConnectionFilePanel")
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK, let file = panel.url { self?.connect(file) }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) { refreshClipboard() }

    func windowDidResignKey(_ notification: Notification) {
        display.router.releaseAll()
        clipboard.stop()
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        NotificationCenter.default.removeObserver(self)
        stopSession()
        Self.windows[id] = nil
    }

    @MainActor private func stopSession() {
        clipboard.stop()
        clipboardEnabled = false
        microphoneEnabled = false
        askingForMicrophone = false
        agentConnected = false
        folderSharingAvailable = false
        sharedFolder = nil
        updatingFolder = false
        sendingFiles = false
        transferResult = nil
        connection?.setSharedFolder(nil, completion: nil)
        connection?.cancelFileCopy()
        display.router.releaseAll()
        display.router.input = nil
        display.detach()
        display.isHidden = true
        form.isHidden = false
        connection?.delegate = nil
        connection?.setMicrophoneForwardingEnabled(false)
        connection?.disconnect()
        connection = nil
        window?.toolbar?.validateVisibleItems()
    }

    @MainActor private func connectionFailed(_ message: String) {
        stopSession()
        form.showStatus(message)
        window?.makeFirstResponder(form.address)
    }

    @MainActor @objc private func appActivationChanged(_ notification: Notification) { refreshClipboard() }

    @MainActor private func refreshClipboard() {
        if clipboardEnabled, agentConnected, window?.isKeyWindow == true, NSApp.isActive, let connection {
            clipboard.start(session: connection.session)
        } else {
            clipboard.stop()
        }
    }

    @MainActor @objc private func toggleClipboard() {
        guard agentConnected else { return }
        clipboardEnabled.toggle()
        refreshClipboard()
    }

    @MainActor private var canSendFiles: Bool {
        agentConnected && connection != nil && !display.isHidden && !sendingFiles
    }

    @MainActor @objc private func chooseFolderToShare() {
        guard folderSharingAvailable, !updatingFolder, let connection, let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Share Folder Read-Only")
        panel.prompt = String(localized: "Share Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url, self.connection === connection else { return }
            self.updateSharedFolder(url)
        }
    }

    @MainActor private func updateSharedFolder(_ folder: URL?) {
        guard let connection, folderSharingAvailable, !updatingFolder else { return }
        updatingFolder = true
        connection.setSharedFolder(folder) { [weak self, weak connection] success in
            guard let connection else { return }
            self?.onMain(connection) { console in
                console.updatingFolder = false
                if success && console.folderSharingAvailable {
                    console.sharedFolder = folder
                    console.window?.toolbar?.validateVisibleItems()
                } else {
                    console.showFileError(String(localized: "The folder could not be shared."))
                }
            }
        }
    }

    @MainActor @objc private func stopSharingFolder() { updateSharedFolder(nil) }

    @MainActor @objc private func chooseFilesToSend() {
        guard canSendFiles, let connection, let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Send Files to Guest")
        panel.prompt = String(localized: "Send Files")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, self.connection === connection else { return }
            _ = self.sendFiles(panel.urls)
        }
    }

    @MainActor @discardableResult private func sendFiles(_ urls: [URL]) -> Bool {
        guard canSendFiles, let connection, !urls.isEmpty else { return false }
        let files = urls.map { $0.resolvingSymlinksInPath() }
        guard files.allSatisfy({ $0.isFileURL && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }) else {
            showFileError(String(localized: "Choose regular files to send, or use Share Folder for a directory."))
            return false
        }

        sendingFiles = true
        transferResult = nil
        window?.toolbar?.validateVisibleItems()
        connection.sendFiles(files) { [weak self, weak connection] error, cancelled in
            guard let connection else { return }
            self?.onMain(connection) { console in
                console.sendingFiles = false
                if cancelled {
                    console.transferResult = String(localized: "Transfer Canceled")
                } else if error != nil {
                    console.transferResult = String(localized: "Transfer Failed")
                    console.showFileError(String(localized: "The files could not be sent. Check file access and the guest agent."))
                } else {
                    console.transferResult = String(localized: "Files Sent")
                }
                console.window?.toolbar?.validateVisibleItems()
            }
        }
        return true
    }

    @MainActor @objc private func cancelTransfer() { connection?.cancelFileCopy() }

    @MainActor private func showFileError(_ message: String) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }

    @MainActor @objc private func toggleMicrophone() {
        guard let connection, !askingForMicrophone, form.isHidden else { return }
        if microphoneEnabled {
            microphoneEnabled = false
            connection.setMicrophoneForwardingEnabled(false)
            return
        }
        askingForMicrophone = true
        Task { @MainActor [weak self] in
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard let self, self.connection === connection, !self.closed else { return }
            self.askingForMicrophone = false
            if granted {
                self.microphoneEnabled = true
                connection.setMicrophoneForwardingEnabled(true)
            } else if let window = self.window {
                let alert = NSAlert()
                alert.messageText = String(localized: "Microphone Access Is Off")
                alert.informativeText = String(localized: "Allow MacTern in System Settings → Privacy & Security → Microphone to send audio to the virtual machine.")
                _ = await alert.beginSheetModal(for: window)
            }
        }
    }

    nonisolated private func onMain(_ connection: CSConnection, _ action: @escaping @MainActor (Console) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed, self.connection === connection else { return }
            action(self)
        }
    }

    nonisolated func spiceConnected(_ connection: CSConnection) {
        onMain(connection) { console in
            if let endpoint = console.manualEndpoint { console.form.remember(endpoint) }
            Self.log.info("SPICE main channel connected")
        }
    }

    nonisolated func spiceDisconnected(_ connection: CSConnection) {
        onMain(connection) { console in
            console.connectionFailed(String(localized: "Disconnected. Open a new .vv file or connect to a SPICE address."))
        }
    }

    nonisolated func spiceError(_ connection: CSConnection, code: CSConnectionError, message: String?) {
        onMain(connection) { console in
            Self.log.error("SPICE connection failed with code \(code.rawValue)")
            let explanation: String
            switch code {
            case .certificate: explanation = String(localized: "The SPICE TLS handshake failed. Check the proxy and server certificate.")
            case .authentication: explanation = String(localized: "SPICE authentication was rejected. Check the password or open a fresh .vv file.")
            case .connect: explanation = String(localized: "Could not reach the SPICE server. Check the address, network, or connection file.")
            default: explanation = String(localized: "The SPICE connection failed.")
            }
            console.connectionFailed(explanation)
        }
    }

    nonisolated func spiceInputAvailable(_ connection: CSConnection, input: CSInput) {
        onMain(connection) { console in
            console.display.router.input = input
            console.display.router.requestMouseMode(server: false)
            console.window?.makeFirstResponder(console.display)
            console.window?.toolbar?.validateVisibleItems()
            Self.log.info("SPICE inputs channel available")
        }
    }

    nonisolated func spiceInputUnavailable(_ connection: CSConnection, input: CSInput) {
        onMain(connection) { console in
            if console.display.router.input === input {
                console.display.router.input = nil
                console.window?.toolbar?.validateVisibleItems()
            }
        }
    }

    nonisolated func spiceDisplayCreated(_ connection: CSConnection, display: CSDisplay) {
        onMain(connection) { console in
            guard console.display.attachedDisplay == nil else { return }
            console.display.attachDisplay(display)
            console.display.isHidden = false
            console.form.isHidden = true
            console.window?.makeFirstResponder(console.display)
            console.window?.toolbar?.validateVisibleItems()
            Self.log.info("SPICE display ready: \(Int(display.displaySize.width)) x \(Int(display.displaySize.height))")
        }
    }

    nonisolated func spiceDisplayUpdated(_ connection: CSConnection, display: CSDisplay) {}
    nonisolated func spiceDisplayDestroyed(_ connection: CSConnection, display: CSDisplay) {
        onMain(connection) { console in
            if console.display.attachedDisplay === display { console.display.detach() }
        }
    }

    nonisolated func spiceAgentConnected(_ connection: CSConnection, supportingFeatures features: CSConnectionAgentFeature) {
        onMain(connection) { console in
            console.agentConnected = true
            console.refreshClipboard()
            Self.log.info("SPICE guest agent connected")
        }
    }
    nonisolated func spiceAgentDisconnected(_ connection: CSConnection) {
        onMain(connection) { console in
            console.agentConnected = false
            console.refreshClipboard()
        }
    }
    nonisolated func spiceFolderSharingAvailable(_ connection: CSConnection, available: Bool) {
        onMain(connection) { console in
            console.folderSharingAvailable = available
            if !available { console.sharedFolder = nil }
            console.window?.toolbar?.validateVisibleItems()
        }
    }
    nonisolated func spiceForwardedPortOpened(_ connection: CSConnection, port: CSPort) {}
    nonisolated func spiceForwardedPortClosed(_ connection: CSConnection, port: CSPort) {}
}

extension Console: NSToolbarDelegate, NSMenuItemValidation {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.keyboardItem, .flexibleSpace, Self.mediaItem, Self.filesItem, Self.viewItem, Self.fullscreenItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case Self.keyboardItem:
            return toolbarMenu(identifier, title: String(localized: "Send Keys"), symbol: "keyboard", menu: keyboardMenu())
        case Self.viewItem:
            return toolbarMenu(identifier, title: String(localized: "Display Scale"), symbol: "viewfinder", menu: zoomMenu())
        case Self.mediaItem:
            return toolbarMenu(identifier, title: String(localized: "Audio and Clipboard"), symbol: "slider.horizontal.3", menu: mediaMenu())
        case Self.filesItem:
            return toolbarMenu(identifier, title: String(localized: "SPICE Files"), symbol: "folder", menu: filesMenu())
        case Self.fullscreenItem:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = String(localized: "Toggle Full Screen")
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(toggleFullscreen)
            return item
        default:
            return nil
        }
    }

    private func toolbarMenu(_ identifier: NSToolbarItem.Identifier, title: String, symbol: String, menu: NSMenu) -> NSToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: identifier)
        item.label = title
        item.toolTip = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.menu = menu
        return item
    }

    private func keyboardMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Send Keys"))
        let ctrlAlt = [MacVirtualKey.control, MacVirtualKey.option]
        let special: [(String, [UInt16])] = [
            ("Ctrl+Alt+Delete", ctrlAlt + [MacVirtualKey.forwardDelete]),
            ("Ctrl+Alt+Backspace", ctrlAlt + [MacVirtualKey.delete]),
            ("Ctrl+Alt+Insert", ctrlAlt + [MacVirtualKey.help]),
        ]
        let functionKeys = [MacVirtualKey.f1, MacVirtualKey.f2, MacVirtualKey.f3, MacVirtualKey.f4, MacVirtualKey.f5,
                            MacVirtualKey.f6, MacVirtualKey.f7, MacVirtualKey.f8, MacVirtualKey.f9, MacVirtualKey.f10,
                            MacVirtualKey.f11, MacVirtualKey.f12]
        for (title, keys) in special { addChord(title, keys: keys, to: menu) }
        menu.addItem(.separator())
        for (index, key) in functionKeys.enumerated() { addChord("Ctrl+Alt+F\(index + 1)", keys: ctrlAlt + [key], to: menu) }
        menu.addItem(.separator())
        addChord("Alt+Tab", keys: [MacVirtualKey.option, MacVirtualKey.tab], to: menu)
        addChord("Alt+F4", keys: [MacVirtualKey.option, MacVirtualKey.f4], to: menu)
        addChord("Ctrl+C", keys: [MacVirtualKey.control, MacVirtualKey.c], to: menu)
        return menu
    }

    private func filesMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "SPICE Files"))
        for (title, action) in [
            (String(localized: "Share Folder Read-Only…"), #selector(chooseFolderToShare)),
            (String(localized: "Stop Sharing Folder"), #selector(stopSharingFolder)),
            (String(localized: "Send Files to Guest…"), #selector(chooseFilesToSend)),
            (String(localized: "Cancel File Transfer"), #selector(cancelTransfer))
        ] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }

    private func mediaMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Audio and Clipboard"))
        let microphone = menu.addItem(withTitle: String(localized: "Forward Microphone"), action: #selector(toggleMicrophone), keyEquivalent: "")
        microphone.target = self
        let clipboard = menu.addItem(withTitle: String(localized: "Share Text Clipboard"), action: #selector(toggleClipboard), keyEquivalent: "")
        clipboard.target = self
        return menu
    }

    private func addChord(_ title: String, keys: [UInt16], to menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: #selector(sendChord(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = keys
    }

    @objc private func sendChord(_ item: NSMenuItem) {
        guard !display.isHidden, let input = display.router.input, let keys = item.representedObject as? [UInt16] else { return }
        let codes = keys.compactMap(SpiceScancode.cocoaSpiceCode(forMacVirtualKey:))
        guard codes.count == keys.count else { return }
        display.router.releaseAll()
        for code in codes { input.send(.press, code: Int32(code)) }
        for code in codes.reversed() { input.send(.release, code: Int32(code)) }
        window?.makeFirstResponder(display)
    }

    private func zoomMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Display Scale"))
        let actions: [(String, Selector, Int)] = [
            (String(localized: "Zoom In"), #selector(changeZoom(_:)), 1),
            (String(localized: "Zoom Out"), #selector(changeZoom(_:)), -1),
            (String(localized: "Actual Size (100%)"), #selector(selectZoom(_:)), 100),
            (String(localized: "Fit to Window"), #selector(selectZoom(_:)), 0),
        ]
        for (title, action, tag) in actions {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
        }
        return menu
    }

    @objc private func toggleFullscreen() { window?.toggleFullScreen(nil) }

    @objc private func selectZoom(_ item: NSMenuItem) { applyZoom(item.tag == 0 ? nil : item.tag) }

    @objc private func changeZoom(_ item: NSMenuItem) { stepZoom(increasing: item.tag > 0) }

    private func nextZoom(increasing: Bool) -> Int? {
        guard !display.isHidden, let viewport = display.viewportInfo(), let window else { return nil }
        let current = Double(viewport.scale) * 100
        if increasing {
            var available = viewport.drawableSize
            if !window.styleMask.contains(.fullScreen), let screen = window.screen {
                let size = window.contentRect(forFrameRect: screen.visibleFrame).size
                available = CGSize(width: size.width * viewport.backingScale, height: size.height * viewport.backingScale)
            }
            let limit = Int((DisplayScale.fitScale(guest: viewport.guestSize, drawable: available) * 100).rounded(.down))
            guard Double(limit) > current + 0.05,
                  let next = Self.zoomSteps.first(where: { Double($0) > current + 0.05 }) else { return nil }
            return min(next, limit)
        }
        return Self.zoomSteps.last { Double($0) < current - 0.05 }
    }

    private func stepZoom(increasing: Bool) {
        if let percent = nextZoom(increasing: increasing) { applyZoom(percent) }
    }

    private func applyZoom(_ percent: Int?) {
        zoomPercent = percent
        display.zoomLimit = percent.map { CGFloat($0) / 100 }
        guard let percent, let window, !window.styleMask.contains(.fullScreen),
              let screen = window.screen, let guest = display.attachedDisplay?.displaySize,
              guest.width > 0, guest.height > 0 else { return }
        let scale = CGFloat(percent) / 100 / window.backingScaleFactor
        let available = window.contentRect(forFrameRect: screen.visibleFrame).size
        let factor = min(scale, DisplayScale.fitScale(guest: guest, drawable: available))
        let current = window.contentRect(forFrameRect: window.frame).size
        let size = CGSize(width: max(current.width, ceil(guest.width * factor)),
                          height: max(current.height, ceil(guest.height * factor)))
        guard size != current else { return }
        let topLeft = CGPoint(x: window.frame.minX, y: window.frame.maxY)
        window.setContentSize(size)
        window.setFrameTopLeftPoint(topLeft)
        window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: true)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(sendChord(_:)) { return !display.isHidden && display.router.input != nil }
        if item.action == #selector(toggleMicrophone) {
            item.state = microphoneEnabled ? .on : .off
            return !display.isHidden && connection != nil && !askingForMicrophone
        }
        if item.action == #selector(toggleClipboard) {
            item.state = clipboardEnabled ? .on : .off
            return !display.isHidden && agentConnected
        }
        if item.action == #selector(chooseFolderToShare) {
            item.toolTip = folderSharingAvailable
                ? String(localized: "In the guest, open dav://127.0.0.1:9843.")
                : String(localized: "Enable SPICE folder sharing for this VM and run spice-webdavd in the guest.")
            return folderSharingAvailable && !updatingFolder && !display.isHidden
        }
        if item.action == #selector(stopSharingFolder) {
            item.title = sharedFolder.map { String(localized: "Stop Sharing “\($0.lastPathComponent)”") }
                ?? String(localized: "Stop Sharing Folder")
            return sharedFolder != nil && !updatingFolder
        }
        if item.action == #selector(chooseFilesToSend) {
            item.toolTip = agentConnected
                ? String(localized: "Drop files from Finder onto the console to send them.")
                : String(localized: "Run the SPICE guest agent to receive files.")
            return canSendFiles
        }
        if item.action == #selector(cancelTransfer) {
            item.title = transferResult ?? String(localized: "Cancel File Transfer")
            return sendingFiles
        }
        let hasDisplay = !display.isHidden && display.attachedDisplay != nil
        if item.action == #selector(selectZoom(_:)) {
            item.state = (zoomPercent ?? 0) == item.tag ? .on : .off
            return hasDisplay
        }
        if item.action == #selector(changeZoom(_:)) { return nextZoom(increasing: item.tag > 0) != nil }
        return true
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad])
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        if modifiers == [.control, .command], key == "f" {
            if !event.isARepeat { toggleFullscreen() }
            return true
        }
        guard !display.isHidden else { return false }
        if (modifiers == .command && (key == "=" || key == "+")) || (modifiers == [.command, .shift] && key == "+") {
            stepZoom(increasing: true)
            return true
        }
        guard modifiers == .command else { return false }
        switch key {
        case "-": stepZoom(increasing: false)
        case "0": applyZoom(100)
        case "9": applyZoom(nil)
        default: return false
        }
        return true
    }
}

private final class ConsoleWindow: NSWindow {
    var onShortcut: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        onShortcut?(event) == true || super.performKeyEquivalent(with: event)
    }
}

enum Preferences {
    static let hideHostCursor = false
}

extension Notification.Name {
    static let hideHostCursorChanged = Notification.Name("MacTernSPICE.hideHostCursorChanged")
}

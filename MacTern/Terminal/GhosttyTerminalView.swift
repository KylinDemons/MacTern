import AppKit
import GhosttyVt

final class GhosttyTerminalView: NSView {
    let core: GhosttyTerminal
    let images = GhosttyTerminalImages()
    var callbacks: TerminalViewCallbacks?
    var broadcastInput: ((TerminalUserInput) -> Void)?
    var inputTextEncoder: ((String) -> [UInt8])?
    var backspaceSendsControlH = false
    var optionAsMeta = true
    var renderingMode = RenderingMode.software {
        didSet { if oldValue != renderingMode { configureRenderer() } }
    }
    var backgroundOpacity: CGFloat = 1 { didSet { requestFrame() } }
    override var acceptsFirstResponder: Bool { true }

    private(set) var gridSize = TerminalGridSize(columns: 80, rows: 24, cellWidth: 0, cellHeight: 0)
    private(set) var theme = TerminalTheme.defaultDark
    private(set) var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private(set) var fonts: [NSFont] = []
    private(set) var cellSize = CGSize(width: 8, height: 16)
    private(set) var usesLigatures = false
    private(set) var antialiasesText = true
    private(set) var cursorPreferences = TerminalCursorPreferences()
    private(set) var cursor = GhosttyRenderStateCursor()
    var markedText = NSAttributedString()
    var markedSelection = NSRange(location: 0, length: 0)
    var keyInputEvent: NSEvent?
    var trackedSelection: GhosttyTrackedGridRef?
    var reportingMouse = false
    var wheelRemainder = CGFloat.zero
    var mouseTrackingArea: NSTrackingArea?

    private let scrollBar = NSScroller()
    private let progressBar = GhosttyTerminalProgress(frame: .zero)
    private var findBar: GhosttyFindBar?
    private var findTask: Task<Void, Never>?
    private var searchNeedle = ""
    private var searchOptions = TerminalFindOptions()
    private var cursorTimer: Timer?
    private var imageRefresh: Task<Void, Never>?
    private var holdRefresh: Task<Void, Never>?
    private var caretAnimation = TerminalCursorAnimation()
    private var cursorTimerInterval: TimeInterval?
    private var framePending = false
    private var reportedFocus: Bool?
    private var automaticHistoryBytes: UInt64?
    private var manualHistoryLines: Int?
    private var rendererCandidates: ArraySlice<GPUBackend> = []
    private var openGLView: OpenGLFrameView?
    private var metalView: MetalFrameView?

    var retainedHistoryBytes: UInt64 {
        var memory = GhosttyTerminalMemoryUsage()
        memory.size = MemoryLayout<GhosttyTerminalMemoryUsage>.size
        guard ghostty_terminal_get(core.handle, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &memory) == GHOSTTY_SUCCESS,
              memory.primary_pages > 1 else { return 0 }
        return memory.primary_resident_bytes
    }

    private var scrollbarWidth: CGFloat {
        scrollBar.isHidden ? 0 : NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    }
    var gridTop: CGFloat { bounds.maxY }

    init?(terminalFrame: CGRect) {
        guard let core = GhosttyTerminal(columns: 80, rows: 24) else { return nil }
        self.core = core
        super.init(frame: terminalFrame)
        wantsLayer = true
        scrollBar.scrollerStyle = .legacy
        scrollBar.isHidden = true
        scrollBar.target = self
        scrollBar.action = #selector(scrollbarChanged)
        addSubview(scrollBar)
        addSubview(progressBar)
        core.send = { [weak self] bytes in self?.callbacks?.send(bytes) }
        core.titleChanged = { [weak self] title in self?.callbacks?.title(title) }
        core.bell = { NSSound.beep() }
        core.progressChanged = { [weak self] report in self?.progressBar.show(report) }
        applyFont(TerminalFontPreferences())
        updateGridSize()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
        cursorTimer?.invalidate()
        imageRefresh?.cancel()
        holdRefresh?.cancel()
        findTask?.cancel()
        ghostty_tracked_grid_ref_free(trackedSelection)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        reportFocus(true)
        resetCursorBlink()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        reportFocus(false)
        requestFrame()
        return true
    }

    override func doCommand(by selector: Selector) { forwardTextCommand() }
    override func selectAll(_ sender: Any?) { selectAllCells() }

    override func keyDown(with event: NSEvent) { handleKeyDown(event) }
    override func keyUp(with event: NSEvent) {
        _ = encodeKey(event, action: GHOSTTY_KEY_ACTION_RELEASE, forwardsUnhandled: true)
    }

    override func flagsChanged(with event: NSEvent) {
        if let flag = Self.modifierKeyFlags[event.keyCode] {
            let action = event.modifierFlags.contains(flag) ? GHOSTTY_KEY_ACTION_PRESS : GHOSTTY_KEY_ACTION_RELEASE
            _ = encodeKey(event, action: action, forwardsUnhandled: true)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleTerminalShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: GHOSTTY_MOUSE_BUTTON_RIGHT) { return nil }
        return terminalMenu()
    }

    override func mouseDown(with event: NSEvent) { handleMouseDown(event) }
    override func mouseDragged(with event: NSEvent) { handleMouseDrag(event) }
    override func mouseUp(with event: NSEvent) { handleMouseUp(event) }
    override func mouseMoved(with event: NSEvent) {
        _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_MOTION, button: nil)
    }
    override func rightMouseUp(with event: NSEvent) {
        _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_RELEASE, button: GHOSTTY_MOUSE_BUTTON_RIGHT)
    }
    override func otherMouseDown(with event: NSEvent) {
        _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: GHOSTTY_MOUSE_BUTTON_MIDDLE)
    }
    override func otherMouseUp(with event: NSEvent) {
        _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_RELEASE, button: GHOSTTY_MOUSE_BUTTON_MIDDLE)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let mouseTrackingArea { removeTrackingArea(mouseTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved], owner: self)
        addTrackingArea(area)
        mouseTrackingArea = area
    }

    override func scrollWheel(with event: NSEvent) { handleScroll(event) }

    override func layout() {
        super.layout()
        scrollBar.frame = CGRect(x: bounds.maxX - scrollbarWidth, y: 0, width: scrollbarWidth, height: gridTop)
        progressBar.frame = CGRect(x: 0, y: gridTop - 2, width: bounds.width, height: 2)
        let findWidth = min(520, max(0, bounds.width - scrollbarWidth - 16))
        findBar?.frame = CGRect(x: bounds.maxX - scrollbarWidth - findWidth - 8, y: bounds.maxY - 40,
                                width: findWidth, height: 32)
        openGLView?.frame = bounds
        metalView?.frame = bounds
        updateGridSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didResignKeyNotification, object: window)
        }
        configureRenderer()
        updateGridSize()
    }

    @objc private func windowFocusChanged() {
        if window?.firstResponder === self { reportFocus(cursorIsFocused) }
        resetCursorBlink()
    }

    func updateReportedFocus(_ focused: Bool) -> Bool {
        guard reportedFocus != focused else { return false }
        reportedFocus = focused
        return true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateGridSize()
    }

    private func updateGridSize() {
        guard bounds.width > scrollbarWidth, gridTop > 0 else { return }
        let scale = window?.backingScaleFactor ?? 1
        core.legacyImages.backingScale = scale
        let size = TerminalGridSize(columns: max(2, Int((bounds.width - scrollbarWidth) / cellSize.width)),
                                    rows: max(2, Int(gridTop / cellSize.height)),
                                    cellWidth: Int((cellSize.width * scale).rounded()),
                                    cellHeight: Int((cellSize.height * scale).rounded()))
        if gridSize != size, core.resize(size) {
            gridSize = size
            caretAnimation.resetMovement()
            callbacks?.resize(size)
        }
        requestFrame()
    }

    func receive(_ bytes: ArraySlice<UInt8>) {
        core.write(bytes)
        requestFrame()
    }

    func applyTheme(_ theme: TerminalTheme) {
        self.theme = theme
        appearance = NSAppearance(named: theme.appearance == .dark ? .darkAqua : .aqua)
        core.applyColors(theme)
        requestFrame()
    }

    func applyFont(_ font: TerminalFontPreferences) {
        let native = font.nativeFont
        self.font = native
        let manager = NSFontManager.shared
        fonts = [native, manager.convert(native, toHaveTrait: .boldFontMask),
                 manager.convert(native, toHaveTrait: .italicFontMask),
                 manager.convert(native, toHaveTrait: [.boldFontMask, .italicFontMask])]
        cellSize = CGSize(width: ceil(("M" as NSString).size(withAttributes: [.font: native]).width),
                          height: ceil(native.ascender - native.descender + max(native.leading, 1)))
        usesLigatures = font.usesLigatures
        antialiasesText = font.antialiasesText
        updateGridSize()
    }

    func applyCursor(_ preferences: TerminalCursorPreferences) {
        cursorPreferences = preferences
        caretAnimation.resetMovement()
        var style = switch preferences.shape {
        case .bar: GHOSTTY_CURSOR_STYLE_BAR
        case .block: GHOSTTY_CURSOR_STYLE_BLOCK
        case .underline: GHOSTTY_CURSOR_STYLE_UNDERLINE
        }
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &style)
        var defaultBlink = preferences.blinks
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &defaultBlink)
        var blink = GhosttyTerminalModeConfig(mode: ghostty_mode_new(12, false), value: preferences.blinks)
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &blink)
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_MODE, &blink)
        resetCursorBlink()
    }

    func limitScrollback(toLines lines: Int) {
        guard manualHistoryLines != lines else { return }
        core.invalidateSearch()
        manualHistoryLines = lines
        automaticHistoryBytes = nil
        var limit = lines
        var bytes = lines == 0 ? 0 : Int(bitPattern: UInt.max)
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes)
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &limit)
        requestFrame()
    }

    func limitScrollback(toBytes bytes: UInt64, force: Bool) {
        if let previous = automaticHistoryBytes, !force {
            let difference = max(bytes, previous) - min(bytes, previous)
            guard difference >= max(1, previous / 8) else { return }
        }
        guard automaticHistoryBytes != bytes else { return }
        core.invalidateSearch()
        automaticHistoryBytes = bytes
        manualHistoryLines = nil
        var limit = Int(clamping: bytes)
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, nil)
        ghostty_terminal_set(core.handle, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &limit)
        requestFrame()
    }

    func requestFrame() {
        guard !framePending else { return }
        framePending = true
        DispatchQueue.main.async { [weak self] in self?.renderFrame() }
    }

    private func renderFrame() {
        framePending = false
        updateImageAnimation()
        guard core.updateRenderState() else { return }
        refreshAfterRenderHold()
        cursor.size = MemoryLayout<GhosttyRenderStateCursor>.size
        ghostty_render_state_get(core.renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor)
        updateScrollbar()
        updateCursorAnimation()
        updateCursorTimer()
        if let openGLView {
            openGLView.presentBitmap(bounds: bounds, dirtyRect: bounds, draw: drawGrid)
        } else if let metalView {
            metalView.presentBitmap(bounds: bounds, draw: drawGrid)
        } else {
            needsDisplay = true
        }
    }

    private func refreshAfterRenderHold() {
        guard let deadline = core.renderHoldDeadline else {
            holdRefresh?.cancel()
            holdRefresh = nil
            return
        }
        guard holdRefresh == nil else { return }
        holdRefresh = Task { [weak self] in
            let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            try? await Task.sleep(for: .seconds(delay + 0.001))
            guard !Task.isCancelled, let self else { return }
            self.holdRefresh = nil
            self.requestFrame()
        }
    }

    private func updateImageAnimation() {
        imageRefresh?.cancel()
        imageRefresh = nil
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return }
        let now = UInt64(ProcessInfo.processInfo.systemUptime * 1_000)
        guard let next = GhosttyTerminalImages.advanceAnimations(core: core, now: now) else { return }
        let delay = max(1, next > now ? next - now : 0)
        imageRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int64(clamping: delay)))
            guard !Task.isCancelled else { return }
            self?.requestFrame()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard openGLView == nil, metalView == nil, let context = NSGraphicsContext.current?.cgContext else { return }
        drawGrid(context, dirtyRect)
    }

    private func configureRenderer() {
        openGLView?.removeFromSuperview()
        metalView?.removeFromSuperview()
        openGLView = nil
        metalView = nil
        rendererCandidates = renderingMode.candidates
        startNextRenderer()
    }

    private func startNextRenderer() {
        if window != nil {
            while let backend = rendererCandidates.popFirst() {
                switch backend {
                case .metal:
                    guard let view = MetalFrameView.make(opaque: false) else { continue }
                    metalView = view
                    view.onFailure = { [weak self, weak view] in
                        guard let self, self.metalView === view else { return }
                        view?.removeFromSuperview()
                        self.metalView = nil
                        self.startNextRenderer()
                    }
                    addSubview(view, positioned: .below, relativeTo: scrollBar)
                    view.frame = bounds
                case .openGL:
                    guard let view = OpenGLFrameView(opaque: false) else { continue }
                    openGLView = view
                    view.onFailure = { [weak self, weak view] in
                        guard let self, self.openGLView === view else { return }
                        view?.removeFromSuperview()
                        self.openGLView = nil
                        self.startNextRenderer()
                    }
                    addSubview(view, positioned: .below, relativeTo: scrollBar)
                    view.frame = bounds
                }
                break
            }
        }
        requestFrame()
    }

    private func updateScrollbar() {
        let state = core.scrollbar
        let history = state.total > state.len ? state.total - state.len : 0
        let isHidden = history == 0
        if scrollBar.isHidden != isHidden {
            scrollBar.isHidden = isHidden
            scrollBar.isEnabled = !isHidden
            needsLayout = true
        }
        guard !isHidden else { return }
        scrollBar.doubleValue = min(1, Double(state.offset) / Double(history))
        scrollBar.knobProportion = Double(state.len) / Double(state.total)
    }

    @objc private func scrollbarChanged() {
        let state = core.scrollbar
        let history = state.total > state.len ? state.total - state.len : 0
        switch scrollBar.hitPart {
        case .decrementLine: core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, delta: -1)
        case .incrementLine: core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, delta: 1)
        case .decrementPage: core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, delta: -gridSize.rows)
        case .incrementPage: core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, delta: gridSize.rows)
        default: core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, row: Int(Double(history) * scrollBar.doubleValue))
        }
        requestFrame()
    }

    var cursorIsFocused: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    private var canAnimateCursor: Bool {
        cursorIsFocused && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func resetCursorBlink() {
        caretAnimation.restartBlink(at: ProcessInfo.processInfo.systemUptime)
        requestFrame()
    }

    private func updateCursorAnimation() {
        let rect = cursor.visible && cursor.viewport_has_value ? cursorGridRect : nil
        let style: TerminalCursorAnimation.Style = switch cursor.visual_style {
        case GHOSTTY_CURSOR_STYLE_BAR: .bar
        case GHOSTTY_CURSOR_STYLE_UNDERLINE: .underline
        default: .block
        }
        caretAnimation.update(target: rect, style: style, cell: cellSize, effects: cursorPreferences.effects,
                              interactive: core.alternateScreen || core.mouseTracking,
                              canAnimate: canAnimateCursor && markedText.length == 0,
                              at: ProcessInfo.processInfo.systemUptime)
    }

    private func updateCursorTimer() {
        let blinks = cursor.blinking && cursor.visible && cursor.viewport_has_value
        let interval: TimeInterval? = if !canAnimateCursor || (!blinks && !caretAnimation.isMoving) {
            nil
        } else if caretAnimation.isMoving || cursorPreferences.effects.smoothBlink {
            1 / 60
        } else {
            0.7
        }

        guard interval != cursorTimerInterval else { return }
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursorTimerInterval = interval
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestFrame() }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorTimer = timer
    }

    var cursorFrame: CGRect {
        caretAnimation.frame(at: ProcessInfo.processInfo.systemUptime) ?? cursorGridRect
    }

    var cursorGridRect: CGRect {
        let column = Int(cursor.viewport_x) - (cursor.wide_tail && cursor.viewport_x > 0 ? 1 : 0)
        return cellRect(column: column, row: Int(cursor.viewport_y), width: cursor.wide_tail ? 2 : 1)
    }

    var cursorAlpha: CGFloat {
        caretAnimation.opacity(blinks: cursor.blinking, focused: cursorIsFocused, canAnimate: canAnimateCursor,
                               effects: cursorPreferences.effects, at: ProcessInfo.processInfo.systemUptime)
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        let action = (sender as? NSMenuItem).flatMap { UInt(exactly: $0.tag) }.flatMap(NSFindPanelAction.init(rawValue:)) ?? .showFindPanel
        switch action {
        case .next: advanceFind(next: true)
        case .previous: advanceFind(next: false)
        case .setFindString: useSelectionForFind()
        default: showFind()
        }
    }

    override func performTextFinderAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let action = NSTextFinder.Action(rawValue: item.tag) else { return }
        switch action {
        case .showFindInterface: showFind()
        case .hideFindInterface: closeFind()
        case .nextMatch: advanceFind(next: true)
        case .previousMatch: advanceFind(next: false)
        case .setSearchString: useSelectionForFind()
        default: break
        }
    }

    func showFind() {
        let bar: GhosttyFindBar
        if let findBar {
            bar = findBar
        } else {
            bar = GhosttyFindBar(frame: .zero)
            bar.queryChanged = { [weak self] in self?.advanceFind(next: true, quiet: true) }
            bar.advance = { [weak self] next in self?.advanceFind(next: next) }
            bar.close = { [weak self] in self?.closeFind() }
            findBar = bar
            addSubview(bar)
            needsLayout = true
        }
        if bar.isHidden || bar.field.stringValue.isEmpty {
            let selected = core.selectionText
            bar.field.stringValue = selected.flatMap { $0.isEmpty ? nil : $0 }
                ?? NSPasteboard(name: .find).string(forType: .string) ?? ""
        }
        bar.isHidden = false
        window?.makeFirstResponder(bar.field)
    }

    private func useSelectionForFind() {
        guard let text = core.selectionText, !text.isEmpty else { return }
        saveFindString(text)
        showFind()
        findBar?.field.stringValue = text
    }

    private func saveFindString(_ text: String) {
        let pasteboard = NSPasteboard(name: .find)
        guard pasteboard.string(forType: .string) != text else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func advanceFind(next: Bool, quiet: Bool = false) {
        findTask?.cancel()
        let visibleBar = findBar.flatMap { $0.isHidden ? nil : $0 }
        let needle = visibleBar?.field.stringValue ?? NSPasteboard(name: .find).string(forType: .string) ?? ""
        let options = findBar?.options ?? TerminalFindOptions()
        guard !needle.isEmpty else {
            searchNeedle = ""
            core.select(nil)
            if !quiet { showFind() }
            requestFrame()
            return
        }

        let changed = searchNeedle != needle || searchOptions != options
        searchNeedle = needle
        searchOptions = options
        saveFindString(needle)
        if changed { core.select(nil) }
        if options == TerminalFindOptions() {
            if changed { core.setSearch(needle) }
            if !core.find(next: next), !quiet { NSSound.beep() }
            requestFrame()
            return
        }

        guard let expression = try? options.expression(for: needle) else {
            if !quiet { NSSound.beep() }
            requestFrame()
            return
        }
        let core = core
        let columns = gridSize.columns
        findTask = Task { [weak self] in
            let found = await core.find(expression, next: next, columns: columns)
            guard !Task.isCancelled else { return }
            if found == false, !quiet { NSSound.beep() }
            self?.requestFrame()
        }
    }

    @objc func closeFind() {
        findTask?.cancel()
        findBar?.isHidden = true
        window?.makeFirstResponder(self)
    }
}

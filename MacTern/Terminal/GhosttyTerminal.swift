import AppKit
import GhosttyVt

/// Owns the C handles. The view, PTY callbacks and timers all access them on the main thread.
final class GhosttyTerminal {
    let handle: GhosttyTerminalHandle
    let renderState: GhosttyRenderState
    let rowIterator: GhosttyRenderStateRowIterator
    let rowCells: GhosttyRenderStateRowCells
    let keyEncoder: GhosttyKeyEncoder
    let keyEvent: GhosttyKeyEvent
    let mouseEncoder: GhosttyMouseEncoder
    let mouseEvent: GhosttyMouseEvent
    let search: GhosttySearch
    let legacyImages = GhosttyLegacyImages()

    var send: ((ArraySlice<UInt8>) -> Void)?
    var titleChanged: ((String) -> Void)?
    var bell: (() -> Void)?
    var progressChanged: ((GhosttyTerminalProgressReport) -> Void)?
    var dark = true
    private(set) var contentRevision: UInt64 = 0
    private var renderHoldStarted: TimeInterval?

    init?(columns: UInt16, rows: UInt16) {
        var terminal: GhosttyTerminalHandle?
        var render: GhosttyRenderState?
        var iterator: GhosttyRenderStateRowIterator?
        var cells: GhosttyRenderStateRowCells?
        var keyEncoder: GhosttyKeyEncoder?
        var keyEvent: GhosttyKeyEvent?
        var mouseEncoder: GhosttyMouseEncoder?
        var mouseEvent: GhosttyMouseEvent?
        var search: GhosttySearch?
        guard ghostty_terminal_new(nil, &terminal, columns, rows) == GHOSTTY_SUCCESS, let terminal,
              ghostty_render_state_new(nil, &render) == GHOSTTY_SUCCESS, let render,
              ghostty_render_state_row_iterator_new(nil, &iterator) == GHOSTTY_SUCCESS, let iterator,
              ghostty_render_state_row_cells_new(nil, &cells) == GHOSTTY_SUCCESS, let cells,
              ghostty_key_encoder_new(nil, &keyEncoder) == GHOSTTY_SUCCESS, let keyEncoder,
              ghostty_key_event_new(nil, &keyEvent) == GHOSTTY_SUCCESS, let keyEvent,
              ghostty_mouse_encoder_new(nil, &mouseEncoder) == GHOSTTY_SUCCESS, let mouseEncoder,
              ghostty_mouse_event_new(nil, &mouseEvent) == GHOSTTY_SUCCESS, let mouseEvent,
              ghostty_search_new(nil, &search, terminal) == GHOSTTY_SUCCESS, let search else {
            ghostty_search_free(search)
            ghostty_mouse_event_free(mouseEvent)
            ghostty_mouse_encoder_free(mouseEncoder)
            ghostty_key_event_free(keyEvent)
            ghostty_key_encoder_free(keyEncoder)
            ghostty_render_state_row_cells_free(cells)
            ghostty_render_state_row_iterator_free(iterator)
            ghostty_render_state_free(render)
            ghostty_terminal_free(terminal)
            return nil
        }
        self.handle = terminal
        renderState = render
        rowIterator = iterator
        rowCells = cells
        self.keyEncoder = keyEncoder
        self.keyEvent = keyEvent
        self.mouseEncoder = mouseEncoder
        self.mouseEvent = mouseEvent
        self.search = search

        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_USERDATA, Unmanaged.passUnretained(self).toOpaque())
        let write: GhosttyTerminalWritePtyFn = { _, userdata, data, count in
            guard let core = GhosttyTerminal.from(userdata), let data, count > 0 else { return }
            core.send?(Array(UnsafeBufferPointer(start: data, count: count))[...])
        }
        let title: GhosttyTerminalTitleChangedFn = { terminal, userdata in
            var title = GhosttyString()
            guard let core = GhosttyTerminal.from(userdata),
                  ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_TITLE, &title) == GHOSTTY_SUCCESS else { return }
            core.titleChanged?(title.string)
        }
        let bell: GhosttyTerminalBellFn = { _, userdata in GhosttyTerminal.from(userdata)?.bell?() }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(write, to: UnsafeRawPointer.self))
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, unsafeBitCast(title, to: UnsafeRawPointer.self))
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(bell, to: UnsafeRawPointer.self))
        let progress: GhosttyTerminalProgressReportFn = { _, userdata, report in
            guard let report else { return }
            GhosttyTerminal.from(userdata)?.progressChanged?(report.pointee)
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, unsafeBitCast(progress, to: UnsafeRawPointer.self))
        let renderHold: GhosttyTerminalRenderHoldFn = { terminal, userdata, held in
            guard let core = GhosttyTerminal.from(userdata) else { return }
            if held {
                ghostty_render_state_update(core.renderState, terminal)
                core.renderHoldStarted = ProcessInfo.processInfo.systemUptime
            } else {
                core.renderHoldStarted = nil
            }
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, unsafeBitCast(renderHold, to: UnsafeRawPointer.self))
        var imageStorage: UInt64 = 32 * 1024 * 1024
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &imageStorage)
        let device: GhosttyTerminalDeviceAttributesFn = { _, _, output in
            guard let output else { return false }
            output.pointee.primary.conformance_level = UInt16(GHOSTTY_DA_CONFORMANCE_VT220)
            output.pointee.primary.features.0 = UInt16(GHOSTTY_DA_FEATURE_SIXEL)
            output.pointee.primary.features.1 = UInt16(GHOSTTY_DA_FEATURE_ANSI_COLOR)
            output.pointee.primary.num_features = 2
            output.pointee.secondary.device_type = UInt16(GHOSTTY_DA_DEVICE_TYPE_VT220)
            return true
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES, unsafeBitCast(device, to: UnsafeRawPointer.self))
        let scheme: GhosttyTerminalColorSchemeFn = { _, userdata, result in
            guard let core = GhosttyTerminal.from(userdata), let result else { return false }
            result.pointee = core.dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
            return true
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, unsafeBitCast(scheme, to: UnsafeRawPointer.self))
    }

    deinit {
        ghostty_search_free(search)
        ghostty_mouse_event_free(mouseEvent)
        ghostty_mouse_encoder_free(mouseEncoder)
        ghostty_key_event_free(keyEvent)
        ghostty_key_encoder_free(keyEncoder)
        ghostty_render_state_row_cells_free(rowCells)
        ghostty_render_state_row_iterator_free(rowIterator)
        ghostty_render_state_free(renderState)
        ghostty_terminal_free(handle)
    }

    private static func from(_ userdata: UnsafeMutableRawPointer?) -> GhosttyTerminal? {
        userdata.map { Unmanaged<GhosttyTerminal>.fromOpaque($0).takeUnretainedValue() }
    }

    func invalidateSearch() { contentRevision &+= 1 }

    func write(_ bytes: ArraySlice<UInt8>) {
        invalidateSearch()
        bytes.withUnsafeBufferPointer { legacyImages.write($0, to: handle) }
    }

    /// Keep the exact frame captured at DEC mode 2026 until the application releases it.
    func updateRenderState() -> Bool {
        if let started = renderHoldStarted {
            guard ProcessInfo.processInfo.systemUptime - started >= 1 else { return true }
            var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2026, false), value: false)
            ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_MODE, &mode)
            renderHoldStarted = nil
        }
        return ghostty_render_state_update(renderState, handle) == GHOSTTY_SUCCESS
    }

    var renderHoldDeadline: TimeInterval? { renderHoldStarted.map { $0 + 1 } }

    func resize(_ size: TerminalGridSize) -> Bool {
        invalidateSearch()
        guard ghostty_terminal_resize(handle, UInt16(clamping: size.columns), UInt16(clamping: size.rows),
                                      UInt32(clamping: size.cellWidth), UInt32(clamping: size.cellHeight)) == GHOSTTY_SUCCESS else { return false }
        legacyImages.grid = size
        return true
    }

    func mode(_ number: UInt16) -> Bool {
        var config = GhosttyTerminalModeConfig(mode: ghostty_mode_new(number, false), value: false)
        return ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_MODE, &config) == GHOSTTY_SUCCESS && config.value
    }

    func scroll(_ tag: GhosttyTerminalScrollViewportTag, delta: Int = 0, row: Int = 0) {
        var value = GhosttyTerminalScrollViewportValue()
        switch tag {
        case GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA: value.delta = delta
        case GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT: value.delta_prompt = delta
        case GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW: value.row = row
        default: break
        }
        ghostty_terminal_scroll_viewport(handle, GhosttyTerminalScrollViewport(tag: tag, value: value))
    }

    var scrollbar: GhosttyTerminalScrollbar {
        var result = GhosttyTerminalScrollbar()
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &result)
        return result
    }

    var alternateScreen: Bool {
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
        return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    var mouseTracking: Bool {
        var tracking = false
        ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking)
        return tracking
    }

    func applyColors(_ theme: TerminalTheme) {
        dark = theme.appearance == .dark
        legacyImages.palette = theme.ansi
        var background = theme.background.ghosttyRGB
        var foreground = theme.foreground.ghosttyRGB
        var cursor = theme.cursor.ghosttyRGB
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background)
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground)
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor)
        var palette = GhosttyRenderStateColors()
        palette.size = MemoryLayout<GhosttyRenderStateColors>.size
        // A fresh render state's palette resets to the library standard on the terminal.
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, nil)
        ghostty_render_state_update(renderState, handle)
        if ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLORS, &palette) == GHOSTTY_SUCCESS {
            withUnsafeMutableBytes(of: &palette.palette) { buffer in
                let colors = buffer.bindMemory(to: GhosttyColorRgb.self)
                for (index, color) in theme.ansi.prefix(16).enumerated() { colors[index] = color.ghosttyRGB }
                ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, colors.baseAddress)
            }
        }
    }

    func gridReference(column: Int, row: Int, tag: GhosttyPointTag = GHOSTTY_POINT_TAG_VIEWPORT) -> GhosttyGridRef? {
        var value = GhosttyPointValue()
        value.coordinate = GhosttyPointCoordinate(x: UInt16(clamping: column), y: UInt32(clamping: row))
        var reference = GhosttyGridRef()
        guard ghostty_terminal_grid_ref(handle, GhosttyPoint(tag: tag, value: value), &reference) == GHOSTTY_SUCCESS else {
            return nil
        }
        return reference
    }

    private func explicitLink(column: Int, row: Int) -> String? {
        guard var reference = gridReference(column: column, row: row) else { return nil }
        var length = 0
        let result = ghostty_grid_ref_hyperlink_uri(&reference, nil, 0, &length)
        guard result == GHOSTTY_OUT_OF_SPACE, length > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        guard ghostty_grid_ref_hyperlink_uri(&reference, &bytes, bytes.count, &length) == GHOSTTY_SUCCESS else { return nil }
        return String(decoding: bytes.prefix(length), as: UTF8.self)
    }

    func link(column: Int, row: Int, columns: Int) -> String? {
        if let link = explicitLink(column: column, row: row) { return link }
        guard let detector = Self.linkDetector else { return nil }
        var text = ""
        var offset = 0
        for x in 0..<columns {
            if x == column { offset = text.utf16.count }
            guard var reference = gridReference(column: x, row: row) else { break }
            var scalars = [UInt32](repeating: 0, count: 32)
            var count = 0
            if ghostty_grid_ref_graphemes(&reference, &scalars, scalars.count, &count) == GHOSTTY_SUCCESS, count > 0 {
                text += String(String.UnicodeScalarView(scalars.prefix(count).compactMap(UnicodeScalar.init)))
            } else {
                text += " "
            }
        }
        let range = NSRange(location: 0, length: text.utf16.count)
        return detector.matches(in: text, range: range).first { NSLocationInRange(offset, $0.range) }?.url?.absoluteString
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    var selection: GhosttySelection? {
        var selection = GhosttySelection()
        return ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == GHOSTTY_SUCCESS ? selection : nil
    }

    func select(_ selection: GhosttySelection?) {
        if var selection {
            ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
        } else {
            ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_SELECTION, nil)
        }
    }

    var selectionText: String? {
        guard var selection else { return nil }
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, handle) == GHOSTTY_SUCCESS, let formatter else { return nil }
        defer { ghostty_formatter_free(formatter) }
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection)
        var unwrap = !selection.rectangle
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap)
        var data: UnsafeMutablePointer<UInt8>?
        var count = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &data, &count) == GHOSTTY_SUCCESS, let data else { return nil }
        defer { ghostty_free(nil, data, count) }
        return String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    }

    func setSearch(_ needle: String) {
        Array(needle.utf8).withUnsafeBufferPointer { buffer in
            var data = GhosttyString(ptr: buffer.baseAddress, len: buffer.count)
            ghostty_search_set(search, GHOSTTY_SEARCH_OPT_NEEDLE, &data)
        }
    }

    func find(next: Bool) -> Bool {
        let result = next ? ghostty_search_select_next(search) : ghostty_search_select_prev(search)
        guard result == GHOSTTY_SUCCESS else { select(nil); return false }
        var match = GhosttySelection()
        guard ghostty_search_get(search, GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &match) == GHOSTTY_SUCCESS else { return false }
        select(match)
        return true
    }
}

typealias GhosttyTerminalHandle = GhosttyVt.GhosttyTerminal

extension GhosttyString {
    var string: String {
        guard let ptr, len > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: ptr, count: len), as: UTF8.self)
    }
}

extension GhosttyColorRgb {
    var nativeColor: NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}

extension TerminalColor {
    var ghosttyRGB: GhosttyColorRgb { GhosttyColorRgb(r: red, g: green, b: blue) }
}

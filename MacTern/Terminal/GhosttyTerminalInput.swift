import AppKit
import GhosttyVt

enum TerminalUserInput {
    case key(NSEvent, action: GhosttyKeyAction, text: String?, composing: Bool)
    case text(String)
    case paste(String)
    case backspace
}

extension GhosttyTerminalView: NSTextInputClient {
    func handleKeyDown(_ event: NSEvent) {
        if handleTerminalShortcut(event) { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { return }
        if flags.contains(.shift) {
            switch Self.keyCodes[event.keyCode] {
            case GHOSTTY_KEY_PAGE_UP:
                scrollLines(-gridSize.rows)
                return
            case GHOSTTY_KEY_PAGE_DOWN:
                scrollLines(gridSize.rows)
                return
            default: break
            }
        }
        if event.keyCode == 51, backspaceSendsControlH, flags.isDisjoint(with: [.control, .option]) {
            dispatchInput(.backspace)
            return
        }

        let action = event.isARepeat ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS
        if optionAsMeta, flags.contains(.option), !hasMarkedText() {
            let text = Self.nonTextKeys.contains(event.keyCode) ? nil
                : event.characters(byApplyingModifiers: flags.subtracting([.option, .control]))
            if encodeKey(event, action: action, text: text) { return }
        }
        if flags.contains(.control) || (!hasMarkedText() && Self.nonTextKeys.contains(event.keyCode)) {
            if encodeKey(event, action: action) { return }
        }

        keyInputEvent = event
        defer { keyInputEvent = nil }
        if inputContext?.handleEvent(event) != true, !hasMarkedText() {
            _ = encodeKey(event, action: action, text: event.characters, forwardsUnhandled: true)
        }
    }

    func handleTerminalShortcut(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.contains(.command)
        else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let character = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == [.command, .option], character == "o" {
            optionAsMeta.toggle()
            return true
        }
        guard modifiers == .command || modifiers == [.command, .shift] else { return false }
        switch character {
        case "f": showFind()
        case "g": advanceFind(next: !modifiers.contains(.shift))
        case "c": copy(nil)
        case "v": paste(nil)
        case "a": selectAll(nil)
        case "k": clearTerminal(nil)
        default: return false
        }
        return true
    }

    @discardableResult
    func encodeKey(_ event: NSEvent, action: GhosttyKeyAction, text: String? = nil,
                   forwardsUnhandled: Bool = false) -> Bool {
        let input = TerminalUserInput.key(event, action: action, text: text, composing: hasMarkedText())
        let handled = receiveUserInput(input)
        if (handled || forwardsUnhandled), !event.modifierFlags.contains(.command),
           Self.modifierKeyFlags[event.keyCode] != .command {
            broadcastInput?(input)
        }
        return handled
    }

    private func dispatchInput(_ input: TerminalUserInput) {
        receiveUserInput(input)
        broadcastInput?(input)
    }

    @discardableResult
    func receiveUserInput(_ input: TerminalUserInput) -> Bool {
        switch input {
        case let .key(event, action, text, composing):
            return writeKey(event, action: action, text: text, composing: composing)
        case .text(let text):
            sendInput((inputTextEncoder?(text) ?? Array(text.utf8))[...])
        case .paste(let text):
            return writePaste(text)
        case .backspace:
            sendInput([0x08][...])
        }
        return true
    }

    private func writeKey(_ event: NSEvent, action: GhosttyKeyAction, text: String?, composing: Bool) -> Bool {
        ghostty_key_encoder_set_from_terminal(core.keyEncoder, core.handle)
        var alt = optionAsMeta ? GHOSTTY_OPTION_AS_ALT_TRUE : GHOSTTY_OPTION_AS_ALT_FALSE
        ghostty_key_encoder_set(core.keyEncoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &alt)
        if optionAsMeta, event.modifierFlags.contains(.option) {
            var escapePrefix = true
            ghostty_key_encoder_set(core.keyEncoder, GHOSTTY_KEY_ENCODER_OPT_ALT_ESC_PREFIX, &escapePrefix)
        }
        ghostty_key_event_set_action(core.keyEvent, action)
        ghostty_key_event_set_key(core.keyEvent, Self.keyCodes[event.keyCode] ?? GHOSTTY_KEY_UNIDENTIFIED)
        ghostty_key_event_set_mods(core.keyEvent, Self.mods(event.modifierFlags))
        let consumed = text == nil ? [] : event.modifierFlags.intersection(optionAsMeta ? [.shift] : [.option, .shift])
        ghostty_key_event_set_consumed_mods(core.keyEvent, Self.mods(consumed))
        ghostty_key_event_set_composing(core.keyEvent, composing)
        let unshifted = event.characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
        ghostty_key_event_set_unshifted_codepoint(core.keyEvent, unshifted)
        let bytes = Array((text ?? "").utf8)
        return bytes.withUnsafeBufferPointer { textBytes in
            ghostty_key_event_set_utf8(core.keyEvent, GhosttyString(ptr: textBytes.baseAddress, len: textBytes.count))
            defer { ghostty_key_event_set_utf8(core.keyEvent, GhosttyString()) }
            var count = 0
            var output = [UInt8](repeating: 0, count: max(128, bytes.count * 4 + 64))
            let capacity = output.count
            guard ghostty_key_encoder_encode(core.keyEncoder, core.keyEvent, &output, capacity, &count) == GHOSTTY_SUCCESS,
                  count > 0 else { return false }
            let result = output.prefix(count)
            if let text, let inputTextEncoder, result.elementsEqual(bytes) {
                sendInput(inputTextEncoder(text)[...])
            } else if let text, let inputTextEncoder, result.first == 0x1b, result.dropFirst().elementsEqual(bytes) {
                sendInput(([0x1b] + inputTextEncoder(text))[...])
            } else {
                sendInput(result)
            }
            return true
        }
    }

    func insertText(_ value: Any, replacementRange: NSRange) {
        let text = (value as? NSAttributedString)?.string ?? (value as? String) ?? ""
        let wasComposing = hasMarkedText()
        unmarkText()
        guard !text.isEmpty else { return }
        if !wasComposing, let event = keyInputEvent,
           encodeKey(event, action: event.isARepeat ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS, text: text) { return }
        dispatchInput(.text(text))
    }

    func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (value as? NSAttributedString) ?? NSAttributedString(string: (value as? String) ?? "")
        markedSelection = selectedRange
        requestFrame()
    }

    func unmarkText() {
        guard hasMarkedText() else { return }
        markedText = NSAttributedString()
        markedSelection = NSRange(location: 0, length: 0)
        requestFrame()
    }

    func hasMarkedText() -> Bool { markedText.length > 0 }
    func markedRange() -> NSRange { hasMarkedText() ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0) }
    func selectedRange() -> NSRange { markedSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle, .foregroundColor] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText() else { return nil }
        let actual = NSIntersectionRange(range, markedRange())
        guard actual.length > 0 else { return nil }
        actualRange?.pointee = actual
        return markedText.attributedSubstring(from: actual)
    }
    func characterIndex(for point: NSPoint) -> Int { 0 }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        guard let window else { return .zero }
        let rect = cellRect(column: Int(cursor.viewport_x), row: Int(cursor.viewport_y))
        return window.convertToScreen(convert(rect, to: nil))
    }

    func forwardTextCommand() {
        guard let event = keyInputEvent else { return }
        _ = encodeKey(event, action: event.isARepeat ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS,
                      forwardsUnhandled: true)
    }

    @objc func copy(_ sender: Any?) {
        guard let text = core.selectionText, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        dispatchInput(.paste(text))
    }

    private func writePaste(_ text: String) -> Bool {
        var input = text.utf8CString
        let inputCount = input.count - 1
        var output = [UInt8](repeating: 0, count: inputCount + 32)
        let capacity = output.count
        var count = 0
        let bracketed = core.mode(2004)
        let encoded = input.withUnsafeMutableBufferPointer {
            ghostty_paste_encode($0.baseAddress, inputCount, bracketed, &output, capacity, &count)
        }
        guard encoded == GHOSTTY_SUCCESS, count > 0 else { return false }
        let bytes = output.prefix(count)
        if let inputTextEncoder {
            sendInput(inputTextEncoder(String(decoding: bytes, as: UTF8.self))[...])
        } else {
            sendInput(bytes)
        }
        return true
    }

    func submitCommand(_ command: String) {
        guard writePaste(command) else { return }
        sendInput([0x0d][...])
    }

    func selectAllCells() {
        var selection = GhosttySelection()
        if ghostty_terminal_select_all(core.handle, &selection) == GHOSTTY_SUCCESS {
            core.select(selection)
            requestFrame()
        }
    }

    @objc func clearTerminal(_ sender: Any?) {
        clearDisplay(redrawPrompt: callbacks?.redrawAfterClear() == true && !core.alternateScreen)
    }

    func clearDisplay(redrawPrompt: Bool = false) {
        core.select(nil)
        core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM)
        core.write(Array((redrawPrompt ? "\u{1b}[3J" : "\u{1b}[H\u{1b}[2J\u{1b}[3J").utf8)[...])
        if redrawPrompt { callbacks?.send([0x0c][...]) }
        requestFrame()
    }

    func terminalMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let actions: [(String, Selector, Bool)] = [
            (String(localized: "Copy"), #selector(copy(_:)), core.selection != nil),
            (String(localized: "Paste"), #selector(paste(_:)), NSPasteboard.general.availableType(from: [.string]) != nil),
            (String(localized: "Select All"), #selector(selectAll(_:)), true),
            (String(localized: "Find…"), #selector(performFindPanelAction(_:)), true),
            (String(localized: "Clear Terminal"), #selector(clearTerminal(_:)), true)
        ]
        for (title, action, enabled) in actions {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
        }
        return menu
    }

    func reportFocus(_ focused: Bool) {
        guard core.mode(1004), updateReportedFocus(focused) else { return }
        var output = [UInt8](repeating: 0, count: 8)
        var count = 0
        if ghostty_focus_encode(focused ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST, &output, 8, &count) == GHOSTTY_SUCCESS {
            callbacks?.send(output.prefix(count))
        }
    }

    func sendInput(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        core.select(nil)
        core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM)
        callbacks?.send(bytes)
        resetCursorBlink()
    }

    func handleMouseDown(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let position = cell(at: event, clamped: false) else { return }
        if event.modifierFlags.contains(.command), let link = core.link(column: position.column, row: position.row, columns: gridSize.columns) {
            if let url = URL(string: link), ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        reportingMouse = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: GHOSTTY_MOUSE_BUTTON_LEFT)
        guard !reportingMouse, let point = core.gridReference(column: position.column, row: position.row) else { return }

        ghostty_tracked_grid_ref_free(trackedSelection)
        trackedSelection = nil
        let coordinate = GhosttyPointCoordinate(x: UInt16(position.column), y: UInt32(position.row))
        let tracked = GhosttyPoint(tag: GHOSTTY_POINT_TAG_VIEWPORT, value: GhosttyPointValue(coordinate: coordinate))
        ghostty_terminal_grid_ref_track(core.handle, tracked, &trackedSelection)

        var selection = GhosttySelection()
        if event.clickCount >= 3 {
            if event.modifierFlags.contains(.command),
               ghostty_terminal_select_output(core.handle, [point], &selection) == GHOSTTY_SUCCESS {
                core.select(selection)
            } else {
                var options = GhosttyTerminalSelectLineOptions()
                options.size = MemoryLayout<GhosttyTerminalSelectLineOptions>.size
                options.ref = point
                if ghostty_terminal_select_line(core.handle, &options, &selection) == GHOSTTY_SUCCESS { core.select(selection) }
            }
        } else if event.clickCount == 2 {
            var options = GhosttyTerminalSelectWordOptions()
            options.size = MemoryLayout<GhosttyTerminalSelectWordOptions>.size
            options.ref = point
            if ghostty_terminal_select_word(core.handle, &options, &selection) == GHOSTTY_SUCCESS { core.select(selection) }
        } else {
            core.select(nil)
        }
        requestFrame()
    }

    func handleMouseDrag(_ event: NSEvent) {
        if reportingMouse {
            _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_MOTION, button: GHOSTTY_MOUSE_BUTTON_LEFT)
            return
        }
        guard let trackedSelection, let position = cell(at: event, clamped: true),
              let end = core.gridReference(column: position.column, row: position.row) else { return }
        var start = GhosttyGridRef()
        guard ghostty_tracked_grid_ref_snapshot(trackedSelection, &start) == GHOSTTY_SUCCESS else { return }
        core.select(GhosttySelection(start: start, end: end, rectangle: event.modifierFlags.contains(.option)))
        requestFrame()
    }

    func handleMouseUp(_ event: NSEvent) {
        if reportingMouse {
            _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_RELEASE, button: GHOSTTY_MOUSE_BUTTON_LEFT)
        }
        reportingMouse = false
        ghostty_tracked_grid_ref_free(trackedSelection)
        trackedSelection = nil
    }

    func reportMouse(_ event: NSEvent, action: GhosttyMouseAction, button: GhosttyMouseButton?) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.shift, .command]), core.mouseTracking,
              cell(at: event, clamped: reportingMouse) != nil else { return false }
        ghostty_mouse_encoder_set_from_terminal(core.mouseEncoder, core.handle)
        let scale = window?.backingScaleFactor ?? 1
        var size = GhosttyMouseEncoderSize()
        size.size = MemoryLayout<GhosttyMouseEncoderSize>.size
        size.cell_width = UInt32(clamping: gridSize.cellWidth)
        size.cell_height = UInt32(clamping: gridSize.cellHeight)
        size.screen_width = UInt32(clamping: gridSize.cellWidth * gridSize.columns)
        size.screen_height = UInt32(clamping: gridSize.cellHeight * gridSize.rows)
        ghostty_mouse_encoder_set(core.mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size)
        var pressed = NSEvent.pressedMouseButtons != 0
        ghostty_mouse_encoder_set(core.mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &pressed)
        ghostty_mouse_event_set_action(core.mouseEvent, action)
        if let button {
            ghostty_mouse_event_set_button(core.mouseEvent, button)
        } else {
            ghostty_mouse_event_clear_button(core.mouseEvent)
        }
        ghostty_mouse_event_set_mods(core.mouseEvent, Self.mods(event.modifierFlags))
        let p = convert(event.locationInWindow, from: nil)
        ghostty_mouse_event_set_position(core.mouseEvent, GhosttyMousePosition(x: Float(p.x * scale), y: Float((gridTop - p.y) * scale)))
        var data = [UInt8](repeating: 0, count: 96)
        var count = 0
        if ghostty_mouse_encoder_encode(core.mouseEncoder, core.mouseEvent, &data, 96, &count) == GHOSTTY_SUCCESS, count > 0 {
            callbacks?.send(data.prefix(count))
        }
        return true
    }

    func handleScroll(_ event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }
        let step = event.hasPreciseScrollingDeltas ? delta / cellSize.height : delta
        wheelRemainder += step
        let lines = Int(wheelRemainder.rounded(.towardZero))
        guard lines != 0 else { return }
        wheelRemainder -= CGFloat(lines)
        let button = lines > 0 ? GHOSTTY_MOUSE_BUTTON_FOUR : GHOSTTY_MOUSE_BUTTON_FIVE
        let steps = min(abs(lines), 64)
        if reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: button) {
            for _ in 1..<steps { _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: button) }
        } else if core.alternateScreen, core.mode(1007) {
            let direction = lines > 0 ? "A" : "B"
            let key = (core.mode(1) ? "\u{1b}O" : "\u{1b}[") + direction
            callbacks?.send(Array(String(repeating: key, count: steps).utf8)[...])
        } else {
            scrollLines(-lines)
        }
    }

    func scrollLines(_ lines: Int) {
        core.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, delta: lines)
        requestFrame()
    }

    private func cell(at event: NSEvent, clamped: Bool) -> (column: Int, row: Int)? {
        let p = convert(event.locationInWindow, from: nil)
        let column = Int(floor(p.x / cellSize.width))
        let row = Int(floor((gridTop - p.y) / cellSize.height))
        if clamped {
            return (min(max(0, column), gridSize.columns - 1), min(max(0, row), gridSize.rows - 1))
        }
        guard (0..<gridSize.columns).contains(column), (0..<gridSize.rows).contains(row) else { return nil }
        return (column, row)
    }

    private static func mods(_ flags: NSEvent.ModifierFlags) -> GhosttyMods {
        var mods: GhosttyMods = 0
        if flags.contains(.shift) { mods |= GhosttyMods(GHOSTTY_MODS_SHIFT) }
        if flags.contains(.control) { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
        if flags.contains(.option) { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
        if flags.contains(.command) { mods |= GhosttyMods(GHOSTTY_MODS_SUPER) }
        if flags.contains(.capsLock) { mods |= GhosttyMods(GHOSTTY_MODS_CAPS_LOCK) }
        return mods
    }

    static let modifierKeyFlags: [UInt16: NSEvent.ModifierFlags] = [
        54: .command, 55: .command, 56: .shift, 57: .capsLock, 58: .option,
        59: .control, 60: .shift, 61: .option, 62: .control
    ]

    private static let nonTextKeys: Set<UInt16> = Set([
        36, 48, 51, 53, 64, 65, 67, 69, 71, 75, 76, 78, 79, 80, 81, 82, 83,
        84, 85, 86, 87, 88, 89, 91, 92, 96, 97, 98, 99, 100, 101, 103, 105,
        106, 107, 109, 111, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122,
        123, 124, 125, 126
    ])

    private static let keyCodes: [UInt16: GhosttyKey] = [
        0: GHOSTTY_KEY_A, 1: GHOSTTY_KEY_S, 2: GHOSTTY_KEY_D,
        3: GHOSTTY_KEY_F, 4: GHOSTTY_KEY_H, 5: GHOSTTY_KEY_G,
        6: GHOSTTY_KEY_Z, 7: GHOSTTY_KEY_X, 8: GHOSTTY_KEY_C,
        9: GHOSTTY_KEY_V, 10: GHOSTTY_KEY_INTL_BACKSLASH, 11: GHOSTTY_KEY_B,
        12: GHOSTTY_KEY_Q, 13: GHOSTTY_KEY_W, 14: GHOSTTY_KEY_E,
        15: GHOSTTY_KEY_R, 16: GHOSTTY_KEY_Y, 17: GHOSTTY_KEY_T,
        18: GHOSTTY_KEY_DIGIT_1, 19: GHOSTTY_KEY_DIGIT_2, 20: GHOSTTY_KEY_DIGIT_3,
        21: GHOSTTY_KEY_DIGIT_4, 22: GHOSTTY_KEY_DIGIT_6, 23: GHOSTTY_KEY_DIGIT_5,
        24: GHOSTTY_KEY_EQUAL, 25: GHOSTTY_KEY_DIGIT_9, 26: GHOSTTY_KEY_DIGIT_7,
        27: GHOSTTY_KEY_MINUS, 28: GHOSTTY_KEY_DIGIT_8, 29: GHOSTTY_KEY_DIGIT_0,
        30: GHOSTTY_KEY_BRACKET_RIGHT, 31: GHOSTTY_KEY_O, 32: GHOSTTY_KEY_U,
        33: GHOSTTY_KEY_BRACKET_LEFT, 34: GHOSTTY_KEY_I, 35: GHOSTTY_KEY_P,
        36: GHOSTTY_KEY_ENTER, 37: GHOSTTY_KEY_L, 38: GHOSTTY_KEY_J,
        39: GHOSTTY_KEY_QUOTE, 40: GHOSTTY_KEY_K, 41: GHOSTTY_KEY_SEMICOLON,
        42: GHOSTTY_KEY_BACKSLASH, 43: GHOSTTY_KEY_COMMA, 44: GHOSTTY_KEY_SLASH,
        45: GHOSTTY_KEY_N, 46: GHOSTTY_KEY_M, 47: GHOSTTY_KEY_PERIOD,
        48: GHOSTTY_KEY_TAB, 49: GHOSTTY_KEY_SPACE, 50: GHOSTTY_KEY_BACKQUOTE,
        51: GHOSTTY_KEY_BACKSPACE, 53: GHOSTTY_KEY_ESCAPE, 54: GHOSTTY_KEY_META_RIGHT,
        55: GHOSTTY_KEY_META_LEFT, 56: GHOSTTY_KEY_SHIFT_LEFT, 57: GHOSTTY_KEY_CAPS_LOCK,
        58: GHOSTTY_KEY_ALT_LEFT, 59: GHOSTTY_KEY_CONTROL_LEFT, 60: GHOSTTY_KEY_SHIFT_RIGHT,
        61: GHOSTTY_KEY_ALT_RIGHT, 62: GHOSTTY_KEY_CONTROL_RIGHT, 64: GHOSTTY_KEY_F17,
        65: GHOSTTY_KEY_NUMPAD_DECIMAL, 67: GHOSTTY_KEY_NUMPAD_MULTIPLY, 69: GHOSTTY_KEY_NUMPAD_ADD,
        71: GHOSTTY_KEY_NUMPAD_CLEAR, 75: GHOSTTY_KEY_NUMPAD_DIVIDE, 76: GHOSTTY_KEY_NUMPAD_ENTER,
        78: GHOSTTY_KEY_NUMPAD_SUBTRACT, 79: GHOSTTY_KEY_F18, 80: GHOSTTY_KEY_F19,
        81: GHOSTTY_KEY_NUMPAD_EQUAL, 82: GHOSTTY_KEY_NUMPAD_0, 83: GHOSTTY_KEY_NUMPAD_1,
        84: GHOSTTY_KEY_NUMPAD_2, 85: GHOSTTY_KEY_NUMPAD_3, 86: GHOSTTY_KEY_NUMPAD_4,
        87: GHOSTTY_KEY_NUMPAD_5, 88: GHOSTTY_KEY_NUMPAD_6, 89: GHOSTTY_KEY_NUMPAD_7,
        91: GHOSTTY_KEY_NUMPAD_8, 92: GHOSTTY_KEY_NUMPAD_9, 96: GHOSTTY_KEY_F5,
        97: GHOSTTY_KEY_F6, 98: GHOSTTY_KEY_F7, 99: GHOSTTY_KEY_F3,
        100: GHOSTTY_KEY_F8, 101: GHOSTTY_KEY_F9, 103: GHOSTTY_KEY_F11,
        105: GHOSTTY_KEY_F13, 106: GHOSTTY_KEY_F16, 107: GHOSTTY_KEY_F14,
        109: GHOSTTY_KEY_F10, 111: GHOSTTY_KEY_F12, 113: GHOSTTY_KEY_F15,
        114: GHOSTTY_KEY_INSERT, 115: GHOSTTY_KEY_HOME, 116: GHOSTTY_KEY_PAGE_UP,
        117: GHOSTTY_KEY_DELETE, 118: GHOSTTY_KEY_F4, 119: GHOSTTY_KEY_END,
        120: GHOSTTY_KEY_F2, 121: GHOSTTY_KEY_PAGE_DOWN, 122: GHOSTTY_KEY_F1,
        123: GHOSTTY_KEY_ARROW_LEFT, 124: GHOSTTY_KEY_ARROW_RIGHT, 125: GHOSTTY_KEY_ARROW_DOWN,
        126: GHOSTTY_KEY_ARROW_UP,
    ]
}

import Darwin

struct TerminalGridSize: Equatable {
    var columns: Int
    var rows: Int
    var cellWidth: Int
    var cellHeight: Int

    var windowSize: winsize {
        winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns),
                ws_xpixel: UInt16(clamping: columns * cellWidth),
                ws_ypixel: UInt16(clamping: rows * cellHeight))
    }
}

struct TerminalViewCallbacks {
    var send: (ArraySlice<UInt8>) -> Void
    var resize: (TerminalGridSize) -> Void
    var title: (String) -> Void
    var redrawAfterClear: () -> Bool
}

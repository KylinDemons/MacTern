import Foundation
import GhosttyVt

struct TerminalFindOptions: Equatable {
    var caseSensitive = false
    var regex = false
    var wholeWord = false

    func expression(for query: String) throws -> NSRegularExpression {
        let source = regex ? query : NSRegularExpression.escapedPattern(for: query)
        return try NSRegularExpression(pattern: wholeWord ? "\\b(?:\(source))\\b" : source,
                                       options: caseSensitive ? [.useUnicodeWordBoundaries] : [.caseInsensitive, .useUnicodeWordBoundaries])
    }
}

private struct SearchCell: Comparable {
    let row: Int
    let column: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.row, lhs.column) < (rhs.row, rhs.column)
    }
}

extension GhosttyTerminal {
    /// Scans logical lines, preserving soft wrap and mapping UTF-16 matches back to terminal cells.
    @MainActor
    func find(_ expression: NSRegularExpression, next: Bool, columns: Int) async -> Bool? {
        let total = Int(clamping: scrollbar.total)
        guard total > 0, columns > 0 else { return false }
        let revision = contentRevision
        let pivot = selectedSearchCell()
        let origin = pivot?.row ?? (next ? total - 1 : 0)
        var row = origin
        var steps = 0
        var wrapped = false
        while !Task.isCancelled {
            guard contentRevision == revision else { return nil }
            var first = row
            while first > 0, isWrapped(row: first - 1) { first -= 1 }
            var last = row
            while last + 1 < total, isWrapped(row: last) { last += 1 }
            let isAnchorLine = first <= origin && origin <= last
            let content = searchLine(rows: first...last, columns: columns)
            let matches = expression.matches(in: content.text, range: NSRange(location: 0, length: content.cells.count))
            let choices = next ? Array(matches.reversed()) : matches
            for match in choices where match.range.length > 0 {
                let start = content.cells[match.range.location]
                let end = content.cells[NSMaxRange(match.range) - 1]
                if isAnchorLine, let pivot, !wrapped, !(next ? start < pivot : start > pivot) { continue }
                if selectMatch(start: start, end: end) { return true }
            }
            if wrapped, isAnchorLine { break }
            row = next ? first - 1 : last + 1
            if row < 0 || row >= total {
                if wrapped { break }
                wrapped = true
                row = next ? total - 1 : 0
            }
            steps += 1
            if steps % 48 == 0 { await Task.yield() }
        }
        guard !Task.isCancelled else { return nil }
        select(nil)
        return false
    }

    private func selectedSearchCell() -> SearchCell? {
        guard var ref = selection?.start else { return nil }
        var position = GhosttyPointCoordinate()
        guard ghostty_terminal_point_from_grid_ref(handle, &ref, GHOSTTY_POINT_TAG_SCREEN, &position) == GHOSTTY_SUCCESS else {
            return nil
        }
        return SearchCell(row: Int(position.y), column: Int(position.x))
    }

    private func selectMatch(start: SearchCell, end: SearchCell) -> Bool {
        guard let first = gridReference(column: start.column, row: start.row, tag: GHOSTTY_POINT_TAG_SCREEN),
              let last = gridReference(column: end.column, row: end.row, tag: GHOSTTY_POINT_TAG_SCREEN) else { return false }
        select(GhosttySelection(start: first, end: last, rectangle: false))
        let range = scrollbar
        let offset = Int(clamping: range.offset)
        let visible = Int(clamping: range.len)
        if start.row < offset || end.row >= offset + visible {
            scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, row: max(0, start.row - visible / 2))
        }
        return true
    }

    private func isWrapped(row: Int) -> Bool {
        guard var reference = gridReference(column: 0, row: row, tag: GHOSTTY_POINT_TAG_SCREEN) else { return false }
        var raw: GhosttyRow = 0
        var wrapped = false
        guard ghostty_grid_ref_row(&reference, &raw) == GHOSTTY_SUCCESS else { return false }
        ghostty_row_get(raw, GHOSTTY_ROW_DATA_WRAP, &wrapped)
        return wrapped
    }

    private func searchLine(rows: ClosedRange<Int>, columns: Int) -> (text: String, cells: [SearchCell]) {
        var text = ""
        var cells: [SearchCell] = []
        var scalars = [UInt32](repeating: 0, count: 32)
        var pendingSpaces: [SearchCell] = []
        for row in rows {
            for column in 0..<columns {
                guard var ref = gridReference(column: column, row: row, tag: GHOSTTY_POINT_TAG_SCREEN) else { break }
                var raw: GhosttyCell = 0
                var wide = GHOSTTY_CELL_WIDE_NARROW
                ghostty_grid_ref_cell(&ref, &raw)
                ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
                if wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD { continue }

                let cell = SearchCell(row: row, column: column)
                var count = 0
                var result = scalars.withUnsafeMutableBufferPointer {
                    ghostty_grid_ref_graphemes(&ref, $0.baseAddress, $0.count, &count)
                }
                if result == GHOSTTY_OUT_OF_SPACE, count > scalars.count {
                    scalars = [UInt32](repeating: 0, count: count)
                    result = scalars.withUnsafeMutableBufferPointer {
                        ghostty_grid_ref_graphemes(&ref, $0.baseAddress, $0.count, &count)
                    }
                }
                if result != GHOSTTY_SUCCESS || count == 0 {
                    pendingSpaces.append(cell)
                } else {
                    if !pendingSpaces.isEmpty {
                        text += String(repeating: " ", count: pendingSpaces.count)
                        cells.append(contentsOf: pendingSpaces)
                        pendingSpaces.removeAll(keepingCapacity: true)
                    }
                    let grapheme = String(String.UnicodeScalarView(scalars.prefix(count).compactMap(UnicodeScalar.init)))
                    text += grapheme
                    cells.append(contentsOf: repeatElement(cell, count: grapheme.utf16.count))
                }
            }
        }
        return (text, cells)
    }
}

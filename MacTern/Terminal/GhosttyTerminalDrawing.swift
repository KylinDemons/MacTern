import AppKit
import CoreText
import GhosttyVt

extension GhosttyTerminalView {
    func cellRect(column: Int, row: Int, width: Int = 1) -> CGRect {
        CGRect(x: CGFloat(column) * cellSize.width, y: gridTop - CGFloat(row + 1) * cellSize.height,
               width: CGFloat(width) * cellSize.width, height: cellSize.height)
    }

    func drawGrid(_ context: CGContext, _ dirtyRect: CGRect) {
        var colors = GhosttyRenderStateColors()
        colors.size = MemoryLayout<GhosttyRenderStateColors>.size
        let hasColors = ghostty_render_state_get(core.renderState, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) == GHOSTTY_SUCCESS
        var background = hasColors ? colors.background.nativeColor : theme.background.nativeColor
        var foreground = hasColors ? colors.foreground.nativeColor : theme.foreground.nativeColor
        if core.mode(5) { swap(&background, &foreground) }

        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: dirtyRect)
        context.setBlendMode(.copy)
        context.setFillColor(background.withAlphaComponent(backgroundOpacity).cgColor)
        context.fill(dirtyRect)
        context.setBlendMode(.normal)
        context.setShouldAntialias(antialiasesText)

        var rows: GhosttyRenderStateRowIterator? = core.rowIterator
        guard ghostty_render_state_get(core.renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rows) == GHOSTTY_SUCCESS else { return }
        let placements = images.placements(core: core, gridTop: gridTop, cellSize: cellSize,
                                           scale: window?.backingScaleFactor ?? 1)
        context.clip(to: CGRect(x: 0, y: gridTop - CGFloat(gridSize.rows) * cellSize.height,
                                width: CGFloat(gridSize.columns) * cellSize.width,
                                height: CGFloat(gridSize.rows) * cellSize.height))
        for placement in placements where placement.layer == GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND {
            context.draw(placement.image, in: placement.rect)
        }

        var textRows: [(Int, [TextRun])] = []
        var rowIndex = 0
        while ghostty_render_state_row_iterator_next(core.rowIterator) {
            let index = rowIndex
            rowIndex += 1
            guard cellRect(column: 0, row: index, width: gridSize.columns).intersects(dirtyRect) else { continue }
            let runs = drawRowBackground(index, foreground: foreground, background: background, in: context)
            textRows.append((index, runs))
        }
        for placement in placements where placement.layer == GHOSTTY_IMAGE_LAYER_BELOW_TEXT {
            context.draw(placement.image, in: placement.rect)
        }
        for (row, runs) in textRows {
            for run in runs {
                drawText(run.text, rect: cellRect(column: run.column, row: row, width: run.columns),
                         style: run.style, foreground: run.foreground, in: context)
            }
        }
        for placement in placements where placement.layer == GHOSTTY_IMAGE_LAYER_ABOVE_TEXT {
            context.draw(placement.image, in: placement.rect)
        }

        if cursor.visible, cursor.viewport_has_value {
            drawCursor(in: context, color: colors.cursor_has_value ? colors.cursor.nativeColor : theme.cursor.nativeColor)
        }
        if markedText.length > 0, cursor.viewport_has_value {
            let rect = cellRect(column: Int(cursor.viewport_x), row: Int(cursor.viewport_y))
            let width = min(bounds.maxX - rect.minX, max(cellSize.width, CGFloat(markedText.length) * cellSize.width))
            context.setFillColor(background.cgColor)
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height))
            drawText(markedText.string, rect: CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height),
                     style: 1 << 8, foreground: foreground, in: context)
        }
    }

    private func drawRowBackground(_ row: Int, foreground defaultForeground: NSColor, background defaultBackground: NSColor,
                         in context: CGContext) -> [TextRun] {
        var cells: GhosttyRenderStateRowCells? = core.rowCells
        guard ghostty_render_state_row_get(core.rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells) == GHOSTTY_SUCCESS else { return [] }
        var selected = GhosttyRenderStateRowSelection()
        selected.size = MemoryLayout<GhosttyRenderStateRowSelection>.size
        let hasSelection = ghostty_render_state_row_get(core.rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &selected) == GHOSTTY_SUCCESS
        var column = 0
        var runs: [TextRun] = []
        var utf8 = [UInt8](repeating: 0, count: 64)
        while ghostty_render_state_row_cells_next(core.rowCells) {
            let x = column
            column += 1
            var style = GhosttyStyle()
            ghostty_render_state_row_cells_get(core.rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style)
            var color = GhosttyColorRgb()
            let cellBackground = ghostty_render_state_row_cells_get(core.rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &color) == GHOSTTY_SUCCESS ? color.nativeColor : nil
            var foreground = ghostty_render_state_row_cells_get(core.rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &color) == GHOSTTY_SUCCESS ? color.nativeColor : defaultForeground
            var background = cellBackground
            if style.flags & CellAttribute.inverse != 0 {
                background = foreground
                foreground = cellBackground ?? defaultBackground
            }
            if hasSelection, (Int(selected.start_x)...Int(selected.end_x)).contains(x) {
                background = theme.selection.nativeColor
                foreground = theme.selectionText.nativeColor
            }
            if let background {
                context.setFillColor(background.cgColor)
                context.fill(cellRect(column: x, row: row))
            }
            guard style.flags & CellAttribute.invisible == 0 else { continue }

            let text = currentGrapheme(using: &utf8)
            if text.isEmpty, style.flags & CellAttribute.decoration == 0 { continue }

            var cell: GhosttyCell = 0
            var width = GHOSTTY_CELL_WIDE_NARROW
            ghostty_render_state_row_cells_get(core.rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &cell)
            ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &width)
            guard width != GHOSTTY_CELL_WIDE_SPACER_TAIL, width != GHOSTTY_CELL_WIDE_SPACER_HEAD else { continue }
            let columns = width == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1
            let glyph = text.isEmpty ? " " : text
            let contiguousASCII = usesLigatures && columns == 1 && glyph.utf8.count == 1
            if contiguousASCII, let last = runs.indices.last, runs[last].canJoin,
               runs[last].column + runs[last].columns == x, runs[last].style == style.flags, runs[last].foreground == foreground {
                runs[last].text += glyph
                runs[last].columns += 1
            } else {
                runs.append(TextRun(column: x, columns: columns, text: glyph, style: style.flags,
                                    foreground: foreground, canJoin: contiguousASCII))
            }
        }

        return runs
    }

    private func currentGrapheme(using bytes: inout [UInt8]) -> String {
        func read(_ buffer: UnsafeMutableBufferPointer<UInt8>) -> (GhosttyResult, Int) {
            var utf8 = GhosttyBuffer(ptr: buffer.baseAddress, cap: buffer.count, len: 0)
            let result = ghostty_render_state_row_cells_get(core.rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &utf8)
            return (result, utf8.len)
        }
        var (result, length) = bytes.withUnsafeMutableBufferPointer { read($0) }
        if result == GHOSTTY_OUT_OF_SPACE, length > bytes.count {
            bytes = [UInt8](repeating: 0, count: length)
            (result, length) = bytes.withUnsafeMutableBufferPointer { read($0) }
        }
        return result == GHOSTTY_SUCCESS ? String(decoding: bytes.prefix(length), as: UTF8.self) : ""
    }

    private func drawText(_ text: String, rect: CGRect, style: UInt16, foreground: NSColor, in context: CGContext) {
        let font = fonts[Int(style & (CellAttribute.bold | CellAttribute.italic))]
        let color = style & CellAttribute.faint == 0 ? foreground : foreground.withAlphaComponent(0.6)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .ligature: usesLigatures ? 1 : 0
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.saveGState()
        context.clip(to: rect)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: rect.minX, y: rect.minY - self.font.descender)
        CTLineDraw(line, context)
        let underline = (style >> 8) & 7
        context.setFillColor(color.cgColor)
        if underline > 0 {
            context.fill(CGRect(x: rect.minX, y: rect.minY + 1, width: rect.width, height: 1))
            if underline == 2 {
                context.fill(CGRect(x: rect.minX, y: rect.minY + 3, width: rect.width, height: 1))
            }
        }
        if style & CellAttribute.strikethrough != 0 {
            context.fill(CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: 1))
        }
        if style & CellAttribute.overline != 0 {
            context.fill(CGRect(x: rect.minX, y: rect.maxY - 1, width: rect.width, height: 1))
        }
        context.restoreGState()
    }

    private func drawCursor(in context: CGContext, color: NSColor) {
        let alpha = cursorAlpha
        guard alpha > 0, markedText.length == 0 else { return }
        let column = Int(cursor.viewport_x) - (cursor.wide_tail && cursor.viewport_x > 0 ? 1 : 0)
        let row = Int(cursor.viewport_y)
        let rect = cursorFrame
        let ink = color.withAlphaComponent(alpha)
        context.saveGState()
        context.setFillColor(ink.cgColor)
        context.setStrokeColor(ink.cgColor)
        if cursorPreferences.effects.castsShadow,
           cursor.visual_style == GHOSTTY_CURSOR_STYLE_BAR || cursor.visual_style == GHOSTTY_CURSOR_STYLE_UNDERLINE {
            context.setShadow(offset: .zero, blur: 3, color: color.withAlphaComponent(alpha / 2).cgColor)
        }
        switch cursor.visual_style {
        case GHOSTTY_CURSOR_STYLE_BAR:
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height))
        case GHOSTTY_CURSOR_STYLE_UNDERLINE:
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 2))
        default:
            if cursorIsFocused, cursor.visual_style != GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW {
                context.fill(rect)
                if var grid = core.gridReference(column: column, row: row) {
                    var scalars = [UInt32](repeating: 0, count: 32)
                    var length = 0
                    if ghostty_grid_ref_graphemes(&grid, &scalars, scalars.count, &length) == GHOSTTY_SUCCESS, length > 0 {
                        let text = String(String.UnicodeScalarView(scalars.prefix(length).compactMap(UnicodeScalar.init)))
                        drawText(text, rect: rect, style: 0, foreground: theme.cursorText.nativeColor.withAlphaComponent(alpha), in: context)
                    }
                }
            } else {
                context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
            }
        }
        context.restoreGState()
    }
}

private struct TextRun {
    let column: Int
    var columns: Int
    var text: String
    let style: UInt16
    let foreground: NSColor
    let canJoin: Bool
}

private enum CellAttribute {
    static let bold: UInt16 = 1 << 0
    static let italic: UInt16 = 1 << 1
    static let faint: UInt16 = 1 << 2
    static let inverse: UInt16 = 1 << 4
    static let invisible: UInt16 = 1 << 5
    static let strikethrough: UInt16 = 1 << 6
    static let overline: UInt16 = 1 << 7
    static let decoration = strikethrough | overline | (7 << 8)
}

import AppKit
import SwiftUI

struct CodeTextView: NSViewRepresentable {
    let editor: RemoteTextEditorWindow

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        // This editor uses temporary layout attributes and line fragments.
        text.layoutManager?.allowsNonContiguousLayout = true
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.textColor = .textColor
        text.backgroundColor = .textBackgroundColor
        text.textContainerInset = NSSize(width: 12, height: 10)
        text.isRichText = false
        text.allowsUndo = true
        text.usesFindBar = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.setAccessibilityLabel(String(localized: "File Contents"))
        text.string = editor.document.text
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.isEditable = !editor.document.isPreview
        text.delegate = context.coordinator

        context.coordinator.text = text
        editor.textView = text
        scroll.borderType = .noBorder
        if editor.document.size <= RemoteTextFile.warningSize {
            let ruler = CodeLineNumbers(scrollView: scroll, text: text)
            scroll.verticalRulerView = ruler
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
            context.coordinator.ruler = ruler
            context.coordinator.refreshHighlights()
        }
        DispatchQueue.main.async { [weak text] in
            guard let text, let window = text.window, window.firstResponder !== text else { return }
            window.makeFirstResponder(text)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text?.isEditable = !editor.document.isPreview && !editor.isSaving
    }

    func makeCoordinator() -> Coordinator { Coordinator(editor: editor) }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        weak var editor: RemoteTextEditorWindow?
        weak var text: NSTextView?
        fileprivate weak var ruler: CodeLineNumbers?
        private var refresh: Task<Void, Never>?

        init(editor: RemoteTextEditorWindow) { self.editor = editor }

        func textDidChange(_ notification: Notification) {
            editor?.textDidChange()
            refreshHighlights()
        }

        func refreshHighlights() {
            guard let text, let ruler, let editor else { return }
            refresh?.cancel()
            ruler.needsDisplay = true
            let syntax = editor.syntax
            refresh = Task { [weak text, weak ruler] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let text, !text.hasMarkedText() else { return }
                let source = text.string
                let analysis = await Task.detached(priority: .userInitiated) {
                    guard source.utf8.count <= Int(RemoteTextFile.warningSize) else {
                        return ([Int](), [(NSRange, TextEditorSyntax.Token)]())
                    }
                    let lines = CodeLineNumbers.lineStarts(in: source)
                    return (lines, syntax.highlights(in: source))
                }.value
                guard !Task.isCancelled, !text.hasMarkedText(), let layout = text.layoutManager else { return }
                let (lines, highlights) = analysis
                ruler?.lineStarts = lines
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: (source as NSString).length))
                for (range, token) in highlights {
                    layout.addTemporaryAttribute(.foregroundColor, value: token.color, forCharacterRange: range)
                }
            }
        }
    }
}

@MainActor private final class CodeLineNumbers: NSRulerView {
    private weak var text: NSTextView?
    var lineStarts = [0] {
        didSet {
            ruleThickness = max(42, CGFloat(String(lineStarts.count).count) * 8 + 18)
            needsDisplay = true
        }
    }

    init(scrollView: NSScrollView, text: NSTextView) {
        self.text = text
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = text
        ruleThickness = 42
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func scrolled() { needsDisplay = true }

    nonisolated static func lineStarts(in source: String) -> [Int] {
        let string = source as NSString
        var starts = [0]
        var location = 0
        while location < string.length {
            let range = string.lineRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(range)
            if location < string.length || [10, 13, 0x2028, 0x2029].contains(string.character(at: location - 1)) {
                starts.append(location)
            }
        }
        return starts
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let text, let layout = text.layoutManager, let container = text.textContainer else { return }
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        let origin = text.textContainerOrigin
        let visible = text.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let length = text.textStorage?.length ?? 0
        layout.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, glyphRange, _ in
            let start = layout.characterIndexForGlyph(at: glyphRange.location)
            if start < length { self.drawNumber(at: start, y: fragment.minY + origin.y, in: text) }
        }
        if layout.extraLineFragmentTextContainer === container {
            drawNumber(at: length, y: layout.extraLineFragmentRect.minY + origin.y, in: text)
        }
    }

    private func drawNumber(at location: Int, y: CGFloat, in text: NSTextView) {
        let point = convert(NSPoint(x: 0, y: y), from: text)
        guard point.y >= -24, point.y <= bounds.height + 24 else { return }
        // Wrapped lines have no matching paragraph offset.
        var lower = 0
        var upper = lineStarts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if lineStarts[middle] < location { lower = middle + 1 } else { upper = middle }
        }
        guard lower < lineStarts.count, lineStarts[lower] == location else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let number = String(lower + 1) as NSString
        number.draw(at: NSPoint(x: bounds.maxX - 8 - number.size(withAttributes: attributes).width,
                               y: point.y + 1), withAttributes: attributes)
    }
}

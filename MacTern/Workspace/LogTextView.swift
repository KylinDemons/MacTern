import SwiftUI

struct LogTextView: NSViewRepresentable {
    let output: String
    var startsAtEnd = true
    var wrapsLines = false

    final class Coordinator {
        var output: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = !wrapsLines
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        text.layoutManager?.allowsNonContiguousLayout = true
        text.isEditable = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize(for: .small), weight: .regular)
        text.textColor = .textColor
        text.textContainerInset = NSSize(width: 5, height: 10)
        text.isHorizontallyResizable = !wrapsLines
        text.textContainer?.widthTracksTextView = wrapsLines
        if wrapsLines {
            text.autoresizingMask.insert(.width)
        } else {
            text.autoresizingMask.remove(.width)
            text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView, output != context.coordinator.output else { return }
        context.coordinator.output = output
        text.string = output
        DispatchQueue.main.async { [weak text] in
            if startsAtEnd {
                text?.scrollToEndOfDocument(nil)
            } else {
                text?.scrollToBeginningOfDocument(nil)
            }
        }
    }
}

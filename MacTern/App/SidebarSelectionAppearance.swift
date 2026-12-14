import AppKit
import SwiftUI

extension View {
    func sidebarRowAccent(_ tint: Color?, selected: Bool) -> some View {
        modifier(SidebarRowAccent(tint: tint, selected: selected))
    }

    func sidebarSelectionAppearance(_ tint: Color?) -> some View {
        background { SidebarSelectionAppearance(usesCustomHighlight: tint != nil) }
    }
}

private extension EnvironmentValues {
    @Entry var sidebarIconTint: Color?
    @Entry var usesNativeSidebarIconForeground = false
}

struct SidebarIcon: View {
    @Environment(\.sidebarIconTint) private var tint
    @Environment(\.appAccentColor) private var accent
    @Environment(\.usesNativeSidebarIconForeground) private var usesNativeForeground
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .foregroundColor(usesNativeForeground ? nil : tint ?? accent)
    }
}

private struct SidebarRowAccent: ViewModifier {
    @Environment(\.self) private var environment
    let tint: Color?
    let selected: Bool

    func body(content: Content) -> some View {
        let fill = selected ? tint : nil
        let foreground = fill.map(contrastingForeground)
        let iconTint = fill == nil ? tint : .white
        content
            .foregroundColor(foreground)
            .environment(\.sidebarIconTint, iconTint)
            .environment(\.usesNativeSidebarIconForeground, selected && tint == nil)
            .fontWeight(fill == nil ? nil : .semibold)
            .listItemTint(iconTint)
            .listRowBackground(fill.map { RoundedRectangle(cornerRadius: 8).fill($0).padding(.horizontal, 10) })
    }

    private func contrastingForeground(for fill: Color) -> Color {
        let color = fill.resolve(in: environment)
        let luminance = 0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
        return luminance > 0.179 ? .black : .white
    }
}

private struct SidebarSelectionAppearance: NSViewRepresentable {
    let usesCustomHighlight: Bool

    func makeNSView(context: Context) -> SidebarHost { SidebarHost() }

    func updateNSView(_ view: SidebarHost, context: Context) {
        view.usesCustomHighlight = usesCustomHighlight
        view.updateHighlight()
    }

    final class SidebarHost: NSView {
        var usesCustomHighlight = false
        private weak var table: NSTableView?
        private var nativeStyle: NSTableView.SelectionHighlightStyle?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateHighlight()
            DispatchQueue.main.async { [weak self] in self?.updateHighlight() }
        }

        override func layout() {
            super.layout()
            updateHighlight()
        }

        func updateHighlight() {
            guard window != nil, usesCustomHighlight else {
                if let nativeStyle { table?.selectionHighlightStyle = nativeStyle }
                table = nil
                nativeStyle = nil
                return
            }

            if table == nil {
                table = sequence(first: self as NSView, next: { $0.superview })
                    .lazy.compactMap { Self.table(in: $0) }.first
                nativeStyle = table?.selectionHighlightStyle
            }

            // Keep AppKit's selection and keyboard navigation while the row supplies the fill.
            if let table, table.selectionHighlightStyle != .none {
                table.selectionHighlightStyle = .none
            }
        }

        private static func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
    }
}

import AppKit
import SwiftUI

struct TerminalThemeSettings: View {
    @Bindable var preferences: AppPreferences
    @Environment(\.colorScheme) private var colorScheme

    private var appAppearance: TerminalTheme.Appearance { colorScheme == .dark ? .dark : .light }

    var body: some View {
        Section {
            Toggle("Sync with App Appearance", isOn: Binding(
                get: { preferences.terminalThemes.followsAppAppearance },
                set: { preferences.terminalThemes.setSync($0, appAppearance: appAppearance) }
            ))
            .toggleStyle(.checkbox)

            picker(String(localized: "Light Terminal Theme"), appearance: .light)
            picker(String(localized: "Dark Terminal Theme"), appearance: .dark)
        } header: {
            Text("Terminal Theme")
        } footer: {
            if !preferences.terminalThemes.followsAppAppearance {
                Text("Choose either theme to set the terminal’s appearance.")
            }
        }
    }

    private func picker(_ title: String, appearance: TerminalTheme.Appearance) -> some View {
        let isActive = !preferences.terminalThemes.followsAppAppearance
            && preferences.terminalThemes.activeAppearance(for: appAppearance) == appearance

        return HStack(spacing: 0) {
            Text(title)
                .lineLimit(1)
                .layoutPriority(1)
                .accessibilityHidden(true)

            Spacer(minLength: 12)

            if isActive {
                Image(systemName: "checkmark")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 2)
                    .help("Active")
                    .accessibilityLabel("Active")
            }

            TerminalThemePicker(
                title: title,
                themes: TerminalTheme.catalog.filter { $0.appearance == appearance },
                selected: preferences.terminalThemes.theme(for: appearance),
                onSelect: { preferences.terminalThemes.select($0) }
            )
        }
    }
}

private struct TerminalThemePicker: NSViewRepresentable {
    private static let swatchSize = NSSize(width: 22, height: 18)

    let title: String
    let themes: [TerminalTheme]
    let selected: TerminalTheme
    let onSelect: (TerminalTheme) -> Void

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.bezelStyle = .rounded
        button.lineBreakMode = .byTruncatingTail
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setAccessibilityLabel(title)
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))

        for theme in themes {
            button.addItem(withTitle: theme.name)
            button.lastItem?.image = swatch(for: theme)
            button.lastItem?.representedObject = theme
        }
        let index = themes.firstIndex { $0.id == selected.id } ?? 0
        button.selectItem(at: index)
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView button: NSPopUpButton, context: Context) -> CGSize? {
        let idealWidth = context.coordinator.idealWidth(for: selected.name, matching: button)
        let height = button.intrinsicContentSize.height
        guard let proposedWidth = proposal.width else {
            return CGSize(width: idealWidth, height: height)
        }
        return CGSize(width: min(idealWidth, max(0, proposedWidth)), height: height)
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.onSelect = onSelect
        button.setAccessibilityLabel(title)
        let index = themes.firstIndex { $0.id == selected.id } ?? 0
        if index != button.indexOfSelectedItem { button.selectItem(at: index) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    final class Coordinator: NSObject {
        var onSelect: (TerminalTheme) -> Void
        private var measuringButton: NSPopUpButton?
        private let swatchPlaceholder = NSImage(size: TerminalThemePicker.swatchSize)
        private var cachedTitle: String?
        private var cachedBezelStyle: NSButton.BezelStyle?
        private var cachedControlSize: NSControl.ControlSize?
        private var cachedFont: NSFont?
        private var cachedWidth: CGFloat = 0

        init(onSelect: @escaping (TerminalTheme) -> Void) {
            self.onSelect = onSelect
        }

        @MainActor
        func idealWidth(for title: String, matching button: NSPopUpButton) -> CGFloat {
            if cachedTitle == title,
               cachedBezelStyle == button.bezelStyle,
               cachedControlSize == button.controlSize,
               cachedFont == button.font {
                return cachedWidth
            }

            let probe = measuringButton ?? {
                let b = NSPopUpButton(frame: .zero, pullsDown: false)
                measuringButton = b
                return b
            }()
            probe.bezelStyle = button.bezelStyle
            probe.controlSize = button.controlSize
            probe.font = button.font
            probe.removeAllItems()
            probe.addItem(withTitle: title)
            probe.lastItem?.image = swatchPlaceholder

            let width = ceil(probe.intrinsicContentSize.width)
            cachedTitle = title
            cachedBezelStyle = button.bezelStyle
            cachedControlSize = button.controlSize
            cachedFont = button.font
            cachedWidth = width
            return width
        }

        @objc func choose(_ sender: NSPopUpButton) {
            guard let theme = sender.selectedItem?.representedObject as? TerminalTheme else { return }
            onSelect(theme)
        }
    }

    private func swatch(for theme: TerminalTheme) -> NSImage {
        NSImage(size: Self.swatchSize, flipped: false) { rect in
            let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
            theme.background.nativeColor.setFill()
            outline.fill()
            theme.foreground.nativeColor.withAlphaComponent(0.28).setStroke()
            outline.stroke()

            let prompt = NSBezierPath()
            prompt.move(to: NSPoint(x: 5.5, y: 12))
            prompt.line(to: NSPoint(x: 9, y: 9))
            prompt.line(to: NSPoint(x: 5.5, y: 6))
            prompt.lineWidth = 1.5
            prompt.lineCapStyle = .round
            prompt.lineJoinStyle = .round
            theme.foreground.nativeColor.setStroke()
            prompt.stroke()

            let cursor = NSBezierPath(rect: NSRect(x: 11.5, y: 5.5, width: 5.5, height: 1.5))
            theme.ansi[4].nativeColor.setFill()
            cursor.fill()
            return true
        }
    }
}

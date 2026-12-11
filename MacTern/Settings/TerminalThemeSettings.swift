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

        return LabeledContent(title) {
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: 13, height: 14)
                    .overlay {
                        if isActive {
                            Image(systemName: "checkmark")
                                .imageScale(.small)
                                .foregroundStyle(.secondary)
                                .help("Active")
                                .accessibilityLabel("Active")
                        }
                    }

                TerminalThemePicker(
                    title: title,
                    themes: TerminalTheme.catalog.filter { $0.appearance == appearance },
                    selected: preferences.terminalThemes.theme(for: appearance),
                    onSelect: { preferences.terminalThemes.select($0) }
                )
                .frame(width: 240)
            }
        }
    }
}

private struct TerminalThemePicker: NSViewRepresentable {
    let title: String
    let themes: [TerminalTheme]
    let selected: TerminalTheme
    let onSelect: (TerminalTheme) -> Void

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.bezelStyle = .rounded
        button.setAccessibilityLabel(title)
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))

        for theme in themes {
            button.addItem(withTitle: theme.name)
            button.lastItem?.image = swatch(for: theme)
            button.lastItem?.representedObject = theme
        }
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView button: NSPopUpButton, context: Context) -> CGSize? {
        let intrinsicSize = button.intrinsicContentSize
        return CGSize(width: proposal.width ?? intrinsicSize.width, height: intrinsicSize.height)
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.onSelect = onSelect
        let index = themes.firstIndex { $0.id == selected.id } ?? 0
        if index != button.indexOfSelectedItem { button.selectItem(at: index) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    final class Coordinator: NSObject {
        var onSelect: (TerminalTheme) -> Void

        init(onSelect: @escaping (TerminalTheme) -> Void) {
            self.onSelect = onSelect
        }

        @objc func choose(_ sender: NSPopUpButton) {
            guard let theme = sender.selectedItem?.representedObject as? TerminalTheme else { return }
            onSelect(theme)
        }
    }

    private func swatch(for theme: TerminalTheme) -> NSImage {
        NSImage(size: NSSize(width: 22, height: 18), flipped: false) { rect in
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

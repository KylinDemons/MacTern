import SwiftUI

enum AppAccentColor: String, CaseIterable, Identifiable {
    case system, blue, purple, pink, red, orange, yellow, green, graphite

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .system: "Follow System"
        case .blue: "Blue"
        case .purple: "Purple"
        case .pink: "Pink"
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .graphite: "Graphite"
        }
    }

    var tint: Color? {
        rgb.map { value in
            Color(red: Double(value >> 16) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
        }
    }

    private var rgb: UInt32? {
        // sRGB swatches from macOS System Settings › Appearance.
        switch self {
        case .system: nil
        case .blue: 0x0091FF
        case .purple: 0xA756A7
        case .pink: 0xFB6BAE
        case .red: 0xE8504F
        case .orange: 0xFA9521
        case .yellow: 0xFFCF30
        case .green: 0x72C358
        case .graphite: 0xA8A8A8
        }
    }
}

extension EnvironmentValues {
    @Entry var appAccentTint: Color? = nil

    var appAccentColor: Color { appAccentTint ?? .accentColor }
}

struct AppAccentStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color { environment.appAccentColor }
}

extension ShapeStyle where Self == AppAccentStyle {
    static var appAccent: Self { Self() }
}

extension View {
    func appAccentColor(_ color: AppAccentColor) -> some View {
        // Themed views apply this preference locally so native controls keep their system styling.
        environment(\.appAccentTint, color.tint)
    }

    func appAccentTint() -> some View {
        modifier(AppAccentTint())
    }
}

private struct AppAccentTint: ViewModifier {
    @Environment(\.appAccentTint) private var tint

    func body(content: Content) -> some View {
        content.tint(tint).accentColor(tint)
    }
}

import SwiftUI

extension EnvironmentValues {
    var workspaceUsesTranslucentSurfaces: Bool {
        if #available(macOS 26, *) {
            return !accessibilityReduceTransparency
        }
        return false
    }
}

struct WorkspaceControlGroup<Content: View>: View {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26, *), usesTranslucency {
            GlassEffectContainer(spacing: 8, content: content)
        } else {
            content()
        }
    }
}

extension View {
    func workspaceBottomBar<Bar: View>(@ViewBuilder content: () -> Bar) -> some View {
        modifier(WorkspaceBottomBar(bar: content()))
    }

    func workspaceControlSurface(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(AdaptiveControlSurface(tint: tint, interactive: interactive))
    }

    func workspaceButtonStyle(prominent: Bool = false, regularTint: Color? = nil) -> some View {
        modifier(WorkspaceButtonStyle(prominent: prominent, regularTint: regularTint))
    }
}

private struct WorkspaceBottomBar<Bar: View>: ViewModifier {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency
    let bar: Bar

    func body(content: Content) -> some View {
        if #available(macOS 26, *), usesTranslucency {
            content.safeAreaBar(edge: .bottom, spacing: 0) { bar }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) { bar }
        }
    }
}

private struct AdaptiveControlSurface: ViewModifier {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26, *), usesTranslucency {
            content.glassEffect(.regular.tint(tint).interactive(interactive), in: Capsule())
        } else {
            let shape = RoundedRectangle(cornerRadius: 6)
            content
                .background(tint ?? .clear, in: shape)
                .background {
                    if reduceTransparency {
                        shape.fill(Color(nsColor: .controlBackgroundColor))
                    } else {
                        shape.fill(.regularMaterial)
                    }
                }
                .overlay {
                    shape.strokeBorder(Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
        }
    }
}

private struct WorkspaceButtonStyle: ViewModifier {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency
    let prominent: Bool
    let regularTint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26, *), usesTranslucency {
            if prominent {
                content.buttonStyle(.glassProminent).appAccentTint()
            } else {
                content.buttonStyle(.glass).tint(regularTint)
            }
        } else if prominent {
            content.buttonStyle(.borderedProminent).appAccentTint()
        } else {
            content.buttonStyle(.bordered).tint(regularTint)
        }
    }
}

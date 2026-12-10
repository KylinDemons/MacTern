import SwiftUI

extension EnvironmentValues {
    var usesWorkspaceLiquidGlass: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            return !accessibilityReduceTransparency
        }
        #endif
        return false
    }
}

struct WorkspaceControlGroup<Content: View>: View {
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), usesLiquidGlass {
            GlassEffectContainer(spacing: 8, content: content)
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

extension View {
    func workspaceBottomBar<Bar: View>(@ViewBuilder content: () -> Bar) -> some View {
        modifier(WorkspaceBottomBar(bar: content()))
    }

    func workspaceControlSurface(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(WorkspaceControlSurface(tint: tint, interactive: interactive))
    }

    func workspaceButtonStyle(prominent: Bool = false, regularTint: Color? = nil) -> some View {
        modifier(WorkspaceButtonStyle(prominent: prominent, regularTint: regularTint))
    }

    func workspaceCard(liquidGlass: Bool = false) -> some View {
        modifier(WorkspaceCardStyle(liquidGlass: liquidGlass))
    }
}

private struct WorkspaceBottomBar<Bar: View>: ViewModifier {
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    let bar: Bar

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), usesLiquidGlass {
            content.safeAreaBar(edge: .bottom, spacing: 0) { bar }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) { bar }
        }
        #else
        content.safeAreaInset(edge: .bottom, spacing: 0) { bar }
        #endif
    }
}

private struct WorkspaceControlSurface: ViewModifier {
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), usesLiquidGlass {
            content.glassEffect(.regular.tint(tint).interactive(interactive), in: Capsule())
        } else {
            classicSurface(content)
        }
        #else
        classicSurface(content)
        #endif
    }

    private func classicSurface(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return content
            .background(tint ?? .clear, in: shape)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay {
                shape.strokeBorder(Color(nsColor: .separatorColor)).allowsHitTesting(false)
            }
    }
}

private struct WorkspaceButtonStyle: ViewModifier {
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    let prominent: Bool
    let regularTint: Color?

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), usesLiquidGlass {
            if prominent {
                content.buttonStyle(.glassProminent).appAccentTint()
            } else {
                content.buttonStyle(.glass).tint(regularTint)
            }
        } else {
            classicButton(content)
        }
        #else
        classicButton(content)
        #endif
    }

    @ViewBuilder
    private func classicButton(_ content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent).appAccentTint()
        } else {
            content.buttonStyle(.bordered).tint(regularTint)
        }
    }
}

private struct WorkspaceCardStyle: ViewModifier {
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    let liquidGlass: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: usesLiquidGlass ? 17 : 10)
        let card = content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)

        #if compiler(>=6.2)
        if #available(macOS 26.0, *), liquidGlass && usesLiquidGlass {
            card.glassEffect(.regular, in: shape)
        } else {
            classicCard(card, in: shape)
        }
        #else
        classicCard(card, in: shape)
        #endif
    }

    private func classicCard(_ card: some View, in shape: RoundedRectangle) -> some View {
        card
            .background(Color(nsColor: .controlBackgroundColor).opacity(usesLiquidGlass ? 0.87 : 1), in: shape)
            .overlay {
                shape.strokeBorder(usesLiquidGlass
                    ? AnyShapeStyle(.quaternary)
                    : AnyShapeStyle(Color(nsColor: .separatorColor)))
                    .allowsHitTesting(false)
            }
    }
}

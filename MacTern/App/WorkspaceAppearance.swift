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

struct WorkspaceBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), usesLiquidGlass {
            backdrop
                .backgroundExtensionEffect()
                .ignoresSafeArea()
        } else {
            windowBackground
        }
        #else
        windowBackground
        #endif
    }

    private var windowBackground: some View {
        Color(nsColor: .windowBackgroundColor)
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }

    #if compiler(>=6.2)
    private var backdrop: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            RadialGradient(
                colors: [Color.accentColor.opacity(colorScheme == .dark ? 0.19 : 0.12), .clear],
                center: .topLeading,
                startRadius: 0,
                endRadius: 650
            )
            RadialGradient(
                colors: [Color.teal.opacity(colorScheme == .dark ? 0.12 : 0.08), .clear],
                center: .bottomTrailing,
                startRadius: 0,
                endRadius: 460
            )
        }
        .accessibilityHidden(true)
    }
    #endif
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

    func workspaceButtonStyle(prominent: Bool = false) -> some View {
        modifier(WorkspaceButtonStyle(prominent: prominent))
    }

    func workspaceCard() -> some View {
        modifier(WorkspaceCardStyle())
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

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), usesLiquidGlass {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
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
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private struct WorkspaceCardStyle: ViewModifier {
    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: usesLiquidGlass ? 17 : 10)
        return content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(usesLiquidGlass ? 0.87 : 1), in: shape)
            .overlay {
                shape.strokeBorder(usesLiquidGlass
                    ? AnyShapeStyle(.quaternary)
                    : AnyShapeStyle(Color(nsColor: .separatorColor)))
                    .allowsHitTesting(false)
            }
    }
}

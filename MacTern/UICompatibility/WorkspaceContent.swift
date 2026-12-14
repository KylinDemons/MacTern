import SwiftUI

extension View {
    func workspaceScrollContentBackground() -> some View {
        modifier(WorkspaceScrollContentBackground())
    }

    func workspaceTextBackground() -> some View {
        modifier(WorkspaceTextBackground())
    }

    func workspaceCard() -> some View {
        modifier(WorkspaceCardStyle())
    }
}

private struct WorkspaceScrollContentBackground: ViewModifier {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency

    func body(content: Content) -> some View {
        content.scrollContentBackground(usesTranslucency ? .hidden : .automatic)
    }
}

private struct WorkspaceTextBackground: ViewModifier {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency

    func body(content: Content) -> some View {
        content.background(usesTranslucency ? Color.clear : Color(nsColor: .textBackgroundColor))
    }
}

private struct WorkspaceCardStyle: ViewModifier {
    @Environment(\.workspaceUsesTranslucentSurfaces) private var usesTranslucency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: usesTranslucency ? 17 : 10)
        let fill = Color(nsColor: .controlBackgroundColor).opacity(usesTranslucency ? 0.87 : 1)
        let border = usesTranslucency ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color(nsColor: .separatorColor))
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: shape)
            .overlay {
                shape.strokeBorder(border).allowsHitTesting(false)
            }
    }
}

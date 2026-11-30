import SwiftUI

struct WorkspaceBar: View {
    let sections: [WorkspaceSection]
    let selection: WorkspaceSection
    let select: (WorkspaceSection) -> Void

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragOffset: CGFloat?

    var body: some View {
        if usesLiquidGlass {
            tabsThatFit
                .padding(.horizontal, 10)
                .padding(.top, 7)
                .padding(.bottom, 12)
        } else {
            VStack(spacing: 0) {
                Divider()
                tabsThatFit
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var tabsThatFit: some View {
        ViewThatFits(in: .horizontal) {
            tabs(showTitles: true)
            tabs(showTitles: false)
        }
        .frame(maxWidth: .infinity)
    }

    private func tabs(showTitles: Bool) -> some View {
        Group {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), usesLiquidGlass {
                glassTabs(showTitles: showTitles)
            } else {
                tabRow(showTitles: showTitles)
            }
            #else
            tabRow(showTitles: showTitles)
            #endif
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private func glassTabs(showTitles: Bool) -> some View {
        let isPressed = dragOffset != nil
        return tabRow(showTitles: showTitles)
            .padding(5)
            .backgroundPreferenceValue(TabBounds.self) { bounds in
                GeometryReader { geometry in
                    let frames = bounds.mapValues { geometry[$0] }
                    if let selectedFrame = frames[selection] {
                        let centers = frames.values.map(\.midX)
                        let x = selectedFrame.midX + (dragOffset ?? 0)
                        let centerX = min(max(x, centers.min() ?? x), centers.max() ?? x)
                        let height = selectedFrame.height + (isPressed && !reduceMotion ? 16 : 0)
                        Color.clear
                            .frame(width: selectedFrame.width, height: height)
                            .background {
                                Capsule().fill(.primary.opacity(isPressed ? 0 : 0.07))
                            }
                            .glassEffect(isPressed ? .regular.interactive(!reduceMotion) : .identity, in: Capsule())
                            .contentShape(Capsule())
                            .gesture(dragSelection(from: selectedFrame.midX, frames: frames))
                            .help(selection.title)
                            .animation(reduceMotion ? nil : .snappy(duration: 0.20), value: isPressed)
                            .position(x: centerX, y: selectedFrame.midY)
                            .animation(reduceMotion || dragOffset != nil ? nil : .smooth(duration: 0.36), value: centerX)
                    }
                }
                .accessibilityHidden(true)
            }
            .background {
                // A pressed selection uses the glass layer. Give it a material track to refract.
                Capsule()
                    .fill(.regularMaterial)
                    .overlay { Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
                    .opacity(isPressed ? 1 : 0)
                    .glassEffect(isPressed ? .identity : .regular, in: Capsule())
            }
    }
    #endif

    private func dragSelection(from start: CGFloat, frames: [WorkspaceSection: CGRect]) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($dragOffset) { value, offset, transaction in
                offset = value.translation.width
                transaction.animation = nil
            }
            .onEnded { value in
                let x = start + value.translation.width
                let candidates = sections.compactMap { section in
                    frames[section].map { (section: section, distance: abs($0.midX - x)) }
                }
                if let closest = candidates.min(by: { $0.distance < $1.distance }) {
                    select(closest.section)
                }
            }
    }

    private func tabRow(showTitles: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(sections) { section in
                tab(section, showTitle: showTitles)
            }
        }
    }

    private func tab(_ section: WorkspaceSection, showTitle: Bool) -> some View {
        let isSelected = section == selection
        let selectedForeground = usesLiquidGlass ? Color.blue : Color(nsColor: .alternateSelectedControlTextColor)
        return Button {
            select(section)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: section.icon)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 16, weight: isSelected ? .semibold : .medium))
                    .accessibilityHidden(true)
                if showTitle {
                    Text(section.title)
                        .font(.caption.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                }
            }
            .frame(minWidth: showTitle ? 54 : 42, minHeight: tabHeight(showTitle: showTitle))
            .padding(.horizontal, showTitle ? 6 : 2)
            .foregroundStyle(isSelected ? selectedForeground : Color.primary)
            .background {
                if isSelected && !usesLiquidGlass {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .selectedContentBackgroundColor))
                }
            }
            .contentShape(usesLiquidGlass ? AnyShape(Capsule()) : AnyShape(RoundedRectangle(cornerRadius: 5)))
        }
        .buttonStyle(.plain)
        // Route pointer events on the selected tab to the interactive glass behind it.
        .allowsHitTesting(!usesLiquidGlass || !isSelected)
        .help(section.title)
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .anchorPreference(key: TabBounds.self, value: .bounds) { [section: $0] }
    }

    private func tabHeight(showTitle: Bool) -> CGFloat {
        if usesLiquidGlass {
            return showTitle ? 44 : 38
        }
        return showTitle ? 38 : 30
    }
}

private struct TabBounds: PreferenceKey {
    static var defaultValue: [WorkspaceSection: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [WorkspaceSection: Anchor<CGRect>], nextValue: () -> [WorkspaceSection: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { current, _ in current })
    }
}

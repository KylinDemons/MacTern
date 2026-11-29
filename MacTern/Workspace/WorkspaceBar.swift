import SwiftUI

struct WorkspaceBar: View {
    let sections: [WorkspaceSection]
    let selection: WorkspaceSection
    let select: (WorkspaceSection) -> Void

    @Environment(\.usesWorkspaceLiquidGlass) private var usesLiquidGlass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var activeTab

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
            if usesLiquidGlass {
                tabRow(showTitles: showTitles)
                    .padding(5)
                    .background(.primary.opacity(0.04), in: Capsule())
                    .workspaceControlSurface(interactive: true)
            } else {
                tabRow(showTitles: showTitles)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .animation(usesLiquidGlass && !reduceMotion ? .snappy(duration: 0.27) : nil, value: selection)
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
        let selectedForeground = usesLiquidGlass ? Color.accentColor : Color(nsColor: .alternateSelectedControlTextColor)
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
                if isSelected {
                    if usesLiquidGlass {
                        Capsule()
                            .fill(Color.accentColor.opacity(0.18))
                            .matchedGeometryEffect(id: showTitle, in: activeTab)
                    } else {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color(nsColor: .selectedContentBackgroundColor))
                    }
                }
            }
            .contentShape(usesLiquidGlass ? AnyShape(Capsule()) : AnyShape(RoundedRectangle(cornerRadius: 5)))
        }
        .buttonStyle(.plain)
        .help(section.title)
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func tabHeight(showTitle: Bool) -> CGFloat {
        if usesLiquidGlass {
            return showTitle ? 44 : 38
        }
        return showTitle ? 38 : 30
    }
}

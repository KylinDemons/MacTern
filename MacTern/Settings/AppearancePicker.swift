import SwiftUI

struct AppearancePicker: View {
    @Binding var selection: AppAppearance

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(AppAppearance.allCases) { appearance in
                let selected = selection == appearance
                Button {
                    selection = appearance
                } label: {
                    VStack(spacing: 8) {
                        AppearanceThumbnail(appearance: appearance)
                            .padding(3)
                            .overlay {
                                RoundedRectangle(cornerRadius: 11)
                                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2)
                            }
                            .accessibilityHidden(true)
                        Text(appearance.title)
                            .font(.callout.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Appearance")
    }
}

private struct AppearanceThumbnail: View {
    let appearance: AppAppearance

    var body: some View {
        GeometryReader { geometry in
            switch appearance {
            case .system:
                sample(dark: false)
                    .overlay {
                        sample(dark: true)
                            .mask(alignment: .trailing) {
                                Rectangle().frame(width: geometry.size.width / 2)
                            }
                    }
            case .light:
                sample(dark: false)
            case .dark:
                sample(dark: true)
            }
        }
        .frame(height: 70)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.12))
        }
    }

    private func sample(dark: Bool) -> some View {
        let ink = dark ? Color.white : Color.black
        let canvas = dark ? Color(white: 0.13) : Color(white: 0.98)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) {
                Circle().fill(.red).frame(width: 4, height: 4)
                Circle().fill(.yellow).frame(width: 4, height: 4)
                Circle().fill(.green).frame(width: 4, height: 4)
                Spacer()
            }
            .padding(.horizontal, 6)
            .frame(height: 14)
            .background(ink.opacity(0.08))

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Capsule().fill(Color.accentColor.opacity(0.6)).frame(height: 5)
                    Capsule().fill(ink.opacity(0.22)).frame(height: 3)
                    Spacer(minLength: 0)
                }
                .padding(5)
                .frame(width: 25)
                .background(ink.opacity(0.06))

                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(Color.accentColor).frame(width: 24, height: 4)
                    Capsule().fill(ink.opacity(0.3)).frame(maxWidth: 44).frame(height: 3)
                    Capsule().fill(ink.opacity(0.16)).frame(maxWidth: 34).frame(height: 3)
                    Spacer(minLength: 0)
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(canvas)
    }
}

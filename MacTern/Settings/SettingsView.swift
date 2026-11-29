import SwiftUI

struct SettingsView: View {
    @Bindable var preferences: AppPreferences
    let workspace: WorkspaceModel

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var section: Section? = .general
    @State private var confirmsReopen = false
    @State private var reopening = false
    @State private var reopenError: String?

    private enum Section: CaseIterable, Identifiable {
        case general, appearance

        var id: Self { self }

        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .appearance: String(localized: "Appearance")
            }
        }

        var icon: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "circle.lefthalf.filled"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $section) {
                ForEach(Section.allCases) { page in
                    Label(page.title, systemImage: page.icon)
                        .padding(.vertical, 4)
                        .tag(page)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(width: 164)
            .background {
                if reduceTransparency {
                    Color(nsColor: .windowBackgroundColor)
                } else {
                    Rectangle().fill(.thinMaterial)
                }
            }

            Divider()

            let page = section ?? .general
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(page.title)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)

                    switch page {
                    case .general: generalSettings
                    case .appearance:
                        AppearancePicker(selection: $preferences.appearance)
                            .workspaceCard()
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 598, idealWidth: 640, minHeight: 270, idealHeight: 316)
        .onAppear(perform: preferences.applyAppearance)
        .alert("Reopen MacTern?", isPresented: $confirmsReopen) {
            Button("Cancel", role: .cancel) {}
            Button("Reopen", action: reopen)
        } message: {
            Text("Reopening MacTern applies the language change and closes active terminal sessions.")
        }
        .alert("Could Not Reopen MacTern", isPresented: Binding(
            get: { reopenError != nil },
            set: { if !$0 { reopenError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reopenError ?? "")
        }
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("Language")
                Spacer()
                Picker("Language", selection: $preferences.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.title).tag(language)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(reopening)
            }
            if preferences.languageChangePending {
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Reopen MacTern to apply the language change.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Reopen…", action: requestReopen)
                        .workspaceButtonStyle(prominent: true)
                        .disabled(reopening)
                }
            }
        }
        .workspaceCard()
    }

    private func requestReopen() {
        if workspace.sessions.contains(where: { $0.state == .running }) {
            confirmsReopen = true
        } else {
            reopen()
        }
    }

    private func reopen() {
        reopening = true
        Task {
            do {
                try await preferences.reopenApplication()
            } catch {
                reopenError = error.localizedDescription
                reopening = false
            }
        }
    }
}

import AppKit
import Observation

enum AppLanguage: CaseIterable, Identifiable {
    case system, simplifiedChinese, americanEnglish

    var id: Self { self }

    var title: String {
        switch self {
        case .system: String(localized: "Follow System")
        case .simplifiedChinese: String(localized: "Simplified Chinese")
        case .americanEnglish: String(localized: "English (US)")
        }
    }

    var identifier: String? {
        switch self {
        case .system: nil
        case .simplifiedChinese: "zh-Hans"
        case .americanEnglish: "en-US"
        }
    }

    init(override identifier: String?) {
        let language = identifier?.lowercased().replacingOccurrences(of: "_", with: "-") ?? ""
        if language == "zh-cn" || language == "zh-hans" || language.hasPrefix("zh-hans-") {
            self = .simplifiedChinese
        } else if language == "en" || language.hasPrefix("en-") {
            self = .americanEnglish
        } else {
            self = .system
        }
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }

    var title: String {
        switch self {
        case .system: String(localized: "Follow System")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    var nativeAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor @Observable
final class AppPreferences {
    private static let languageKey = "AppleLanguages"
    private static let appearanceKey = "appAppearance.v1"

    private let defaults: UserDefaults
    private let launchLanguage: AppLanguage

    var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            if let identifier = language.identifier {
                defaults.set([identifier], forKey: Self.languageKey)
            } else {
                defaults.removeObject(forKey: Self.languageKey)
            }
        }
    }

    var appearance: AppAppearance {
        didSet {
            guard appearance != oldValue else { return }
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            applyAppearance()
        }
    }

    var languageChangePending: Bool { language != launchLanguage }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Read the per-app domain so inherited global preferences mean Follow System.
        let domain = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) }
        let override = (domain?[Self.languageKey] as? [String])?.first
        let initialLanguage = AppLanguage(override: override)
        launchLanguage = initialLanguage
        language = initialLanguage
        appearance = defaults.string(forKey: Self.appearanceKey)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
    }

    func applyAppearance() {
        NSApp?.appearance = appearance.nativeAppearance
    }

    func reopenApplication() async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        NSApp.terminate(nil)
    }
}

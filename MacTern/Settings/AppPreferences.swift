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

enum MainWindowCloseBehavior: String, CaseIterable, Identifiable {
    case keepRunning, quit

    var id: Self { self }

    var title: String {
        switch self {
        case .keepRunning: String(localized: "Keep Running in the Dock")
        case .quit: String(localized: "Quit MacTern")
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

enum FileIconStyle: String, CaseIterable, Identifiable {
    case minimal, atom

    var id: Self { self }

    var title: String {
        switch self {
        case .minimal: String(localized: "Minimal")
        case .atom: "Atom File Icons"
        }
    }
}

struct TerminalThemePreferences: Codable, Equatable {
    private(set) var followsAppAppearance = true
    private var independentAppearance = TerminalTheme.Appearance.dark
    private var lightThemeID = TerminalTheme.defaultLight.id
    private var darkThemeID = TerminalTheme.defaultDark.id

    func theme(for appearance: TerminalTheme.Appearance) -> TerminalTheme {
        TerminalTheme.preset(id: appearance == .light ? lightThemeID : darkThemeID, for: appearance)
    }

    func activeAppearance(for appAppearance: TerminalTheme.Appearance) -> TerminalTheme.Appearance {
        followsAppAppearance ? appAppearance : independentAppearance
    }

    mutating func setSync(_ enabled: Bool, appAppearance: TerminalTheme.Appearance) {
        guard enabled != followsAppAppearance else { return }
        if !enabled { independentAppearance = appAppearance }
        followsAppAppearance = enabled
    }

    mutating func select(_ theme: TerminalTheme) {
        switch theme.appearance {
        case .light: lightThemeID = theme.id
        case .dark: darkThemeID = theme.id
        }
        if !followsAppAppearance { independentAppearance = theme.appearance }
    }
}

@MainActor @Observable
final class AppPreferences {
    private static let languageKey = "AppleLanguages"
    private static let mainWindowCloseBehaviorKey = "mainWindowCloseBehavior.v1"
    private static let appearanceKey = "appAppearance.v1"
    private static let accentColorKey = "appAccentColor.v1"
    private static let fileIconStyleKey = "fileIconStyle.v1"
    private static let remembersLastFilePathKey = "remembersLastFilePath.v1"
    private static let lastFilePathsKey = "lastFilePaths.v1"
    private static let preventSystemSleepKey = "preventSystemSleep.v1"
    private static let terminalThemeKey = "terminalTheme.v1"
    private static let terminalFontKey = "terminalFont.v1"
    private static let terminalCursorKey = "terminalCursor.v1"
    private static let terminalEncodingKey = "terminalEncoding.v1"
    private static let terminalTypeKey = "terminalType.v1"
    private static let terminalRenderingModeKey = "terminalRenderingMode.v1"
    private static let x11GPUAccelerationKey = "x11GPUAcceleration.v1"
    private static let x11RenderingModeKey = "x11RenderingMode.v1"
    private static let terminalBackspaceSendsControlHKey = "terminalBackspaceSendsControlH.v1"
    private static let terminalScrollbackLinesKey = "terminalScrollbackLines.v1"
    private static let terminalScrollbackAutomaticKey = "terminalScrollbackAutomatic.v1"

    private let defaults: UserDefaults
    private let launchLanguage: AppLanguage
    private let terminalSleepPrevention: TerminalSleepPrevention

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

    var mainWindowCloseBehavior: MainWindowCloseBehavior {
        didSet {
            guard mainWindowCloseBehavior != oldValue else { return }
            defaults.set(mainWindowCloseBehavior.rawValue, forKey: Self.mainWindowCloseBehaviorKey)
        }
    }

    var appearance: AppAppearance {
        didSet {
            guard appearance != oldValue else { return }
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            applyAppearance()
        }
    }

    var accentColor: AppAccentColor {
        didSet {
            guard accentColor != oldValue else { return }
            defaults.set(accentColor.rawValue, forKey: Self.accentColorKey)
        }
    }

    var fileIconStyle: FileIconStyle {
        didSet {
            guard fileIconStyle != oldValue else { return }
            defaults.set(fileIconStyle.rawValue, forKey: Self.fileIconStyleKey)
        }
    }

    var remembersLastFilePath: Bool {
        didSet {
            guard remembersLastFilePath != oldValue else { return }
            defaults.set(remembersLastFilePath, forKey: Self.remembersLastFilePathKey)
            if !remembersLastFilePath { defaults.removeObject(forKey: Self.lastFilePathsKey) }
        }
    }

    var preventSystemSleep: TerminalSleepPrevention.Mode {
        didSet {
            guard preventSystemSleep != oldValue else { return }
            defaults.set(preventSystemSleep.rawValue, forKey: Self.preventSystemSleepKey)
            terminalSleepPrevention.mode = preventSystemSleep
        }
    }

    var terminalThemes: TerminalThemePreferences {
        didSet {
            guard terminalThemes != oldValue, let data = try? JSONEncoder().encode(terminalThemes) else { return }
            defaults.set(data, forKey: Self.terminalThemeKey)
        }
    }

    var terminalFont: TerminalFontPreferences {
        didSet {
            guard terminalFont != oldValue, let data = try? JSONEncoder().encode(terminalFont) else { return }
            defaults.set(data, forKey: Self.terminalFontKey)
        }
    }

    var terminalCursor: TerminalCursorPreferences {
        didSet {
            guard terminalCursor != oldValue, let data = try? JSONEncoder().encode(terminalCursor) else { return }
            defaults.set(data, forKey: Self.terminalCursorKey)
        }
    }

    var terminalEncoding: TerminalEncoding {
        didSet {
            guard terminalEncoding != oldValue else { return }
            defaults.set(terminalEncoding.rawValue, forKey: Self.terminalEncodingKey)
        }
    }

    var terminalType: TerminalType {
        didSet {
            guard terminalType != oldValue else { return }
            defaults.set(terminalType.name, forKey: Self.terminalTypeKey)
        }
    }

    var terminalRenderingMode: RenderingMode {
        didSet {
            guard terminalRenderingMode != oldValue else { return }
            defaults.set(terminalRenderingMode.rawValue, forKey: Self.terminalRenderingModeKey)
        }
    }

    var x11RenderingMode: RenderingMode {
        didSet {
            guard x11RenderingMode != oldValue else { return }
            defaults.set(x11RenderingMode.rawValue, forKey: Self.x11RenderingModeKey)
        }
    }

    var terminalBackspaceSendsControlH: Bool {
        didSet {
            guard terminalBackspaceSendsControlH != oldValue else { return }
            defaults.set(terminalBackspaceSendsControlH, forKey: Self.terminalBackspaceSendsControlHKey)
        }
    }

    var terminalScrollback: TerminalScrollbackPreferences {
        didSet {
            if terminalScrollback.lines != oldValue.lines {
                defaults.set(terminalScrollback.lines, forKey: Self.terminalScrollbackLinesKey)
            }
            if terminalScrollback.usesAvailableMemory != oldValue.usesAvailableMemory {
                defaults.set(terminalScrollback.usesAvailableMemory, forKey: Self.terminalScrollbackAutomaticKey)
            }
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
        mainWindowCloseBehavior = defaults.string(forKey: Self.mainWindowCloseBehaviorKey)
            .flatMap(MainWindowCloseBehavior.init(rawValue:)) ?? .quit
        appearance = defaults.string(forKey: Self.appearanceKey)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
        accentColor = defaults.string(forKey: Self.accentColorKey)
            .flatMap(AppAccentColor.init(rawValue:)) ?? .system
        fileIconStyle = defaults.string(forKey: Self.fileIconStyleKey)
            .flatMap(FileIconStyle.init(rawValue:)) ?? .minimal
        remembersLastFilePath = defaults.bool(forKey: Self.remembersLastFilePathKey)
        let sleepPreventionMode = defaults.string(forKey: Self.preventSystemSleepKey)
            .flatMap(TerminalSleepPrevention.Mode.init(rawValue:)) ?? .off
        preventSystemSleep = sleepPreventionMode
        terminalSleepPrevention = TerminalSleepPrevention(mode: sleepPreventionMode)
        terminalThemes = defaults.data(forKey: Self.terminalThemeKey)
            .flatMap { try? JSONDecoder().decode(TerminalThemePreferences.self, from: $0) }
            ?? TerminalThemePreferences()
        terminalFont = defaults.data(forKey: Self.terminalFontKey)
            .flatMap { try? JSONDecoder().decode(TerminalFontPreferences.self, from: $0) }
            ?? TerminalFontPreferences()
        terminalCursor = defaults.data(forKey: Self.terminalCursorKey)
            .flatMap { try? JSONDecoder().decode(TerminalCursorPreferences.self, from: $0) }
            ?? TerminalCursorPreferences()
        terminalEncoding = defaults.string(forKey: Self.terminalEncodingKey)
            .flatMap(TerminalEncoding.init(rawValue:)) ?? .utf8
        terminalType = defaults.string(forKey: Self.terminalTypeKey)
            .flatMap(TerminalType.init(rawValue:)) ?? .default
        terminalRenderingMode = defaults.string(forKey: Self.terminalRenderingModeKey)
            .flatMap(RenderingMode.init(rawValue:)) ?? .automatic
        let legacyX11Acceleration = defaults.object(forKey: Self.x11GPUAccelerationKey) as? Bool
        x11RenderingMode = defaults.string(forKey: Self.x11RenderingModeKey)
            .flatMap(RenderingMode.init(rawValue:)) ?? (legacyX11Acceleration == false ? .software : .automatic)
        terminalBackspaceSendsControlH = defaults.bool(forKey: Self.terminalBackspaceSendsControlHKey)
        terminalScrollback = TerminalScrollbackPreferences(
            lines: defaults.object(forKey: Self.terminalScrollbackLinesKey) == nil
                ? TerminalScrollbackPreferences.defaultLines : defaults.integer(forKey: Self.terminalScrollbackLinesKey),
            usesAvailableMemory: defaults.object(forKey: Self.terminalScrollbackAutomaticKey) == nil
                ? TerminalScrollbackPreferences.defaultUsesAvailableMemory
                : defaults.bool(forKey: Self.terminalScrollbackAutomaticKey)
        )
    }

    private var lastFilePaths: [String: String] {
        get { defaults.dictionary(forKey: Self.lastFilePathsKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.lastFilePathsKey) }
    }

    func lastFilePath(for hostID: UUID) -> String? {
        remembersLastFilePath ? lastFilePaths[hostID.uuidString] : nil
    }

    func rememberFilePath(_ path: String, for hostID: UUID) {
        guard remembersLastFilePath, lastFilePath(for: hostID) != path else { return }
        lastFilePaths[hostID.uuidString] = path
    }

    func forgetFilePath(for hostID: UUID) {
        var paths = lastFilePaths
        guard paths.removeValue(forKey: hostID.uuidString) != nil else { return }
        lastFilePaths = paths
    }

    func applyAppearance() {
        NSApp?.appearance = appearance.nativeAppearance
    }

    func updateTerminalActivity(_ hasActiveTerminal: Bool) {
        terminalSleepPrevention.hasActiveTerminal = hasActiveTerminal
    }

    func reopenApplication() async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        NSApp.terminate(nil)
    }
}

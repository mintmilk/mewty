import Foundation

/// Parsed legacy theme slot preferences from `~/.config/otty/config.toml`.
public struct OttyThemePreferences: Equatable, Sendable {
    public let lightThemeName: String?
    public let darkThemeName: String?

    public init(lightThemeName: String?, darkThemeName: String?) {
        self.lightThemeName = lightThemeName
        self.darkThemeName = darkThemeName
    }
}

public typealias ThemePreferences = OttyThemePreferences
public typealias ImportedThemePreferences = OttyThemePreferences

/// Resolved theme preferences returned from a one-time legacy migration pass.
public struct MigratedThemePreferences: Equatable, Sendable {
    public let followSystemAppearance: Bool
    public let selectedThemeName: String
    public let lightThemeName: String
    public let darkThemeName: String

    public init(
        followSystemAppearance: Bool,
        selectedThemeName: String,
        lightThemeName: String,
        darkThemeName: String
    ) {
        self.followSystemAppearance = followSystemAppearance
        self.selectedThemeName = selectedThemeName
        self.lightThemeName = lightThemeName
        self.darkThemeName = darkThemeName
    }
}

/// Isolates one-time migration from legacy `UserDefaults` (`mewty.theme.*`) keys
/// and legacy `~/.config/otty/config.toml` theme slots (`theme`, `theme-dark`).
public enum OttyThemeMigrator {
    public enum LegacyDefaultsKey {
        public static let hasInitialized = "mewty.theme.initialized.v1"
        public static let followSystem = "mewty.theme.followSystemAppearance"
        public static let selectedTheme = "mewty.theme.selected"
        public static let lightTheme = "mewty.theme.light"
        public static let darkTheme = "mewty.theme.dark"
    }

    public static func defaultConfigURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory.appendingPathComponent(".config/otty/config.toml")
    }

    /// Parses root-level `theme = "..."` and `theme-dark = "..."` entries from a legacy
    /// `config.toml` file without allowing keys inside `[[...]]` or `[section]` blocks to leak.
    public static func parseConfigPreferences(_ contents: String) -> OttyThemePreferences {
        let sections = TOMLScanner.parseSections(contents)
        let root = sections[""] ?? [:]
        return OttyThemePreferences(
            lightThemeName: root["theme"]?.stringValue,
            darkThemeName: root["theme-dark"]?.stringValue
        )
    }

    /// Migrates previously persisted `mewty.theme.*` `UserDefaults` values when present.
    public static func migrateFromUserDefaults(_ userDefaults: UserDefaults) -> MigratedThemePreferences? {
        guard userDefaults.bool(forKey: LegacyDefaultsKey.hasInitialized) else {
            return nil
        }
        return MigratedThemePreferences(
            followSystemAppearance: userDefaults.bool(forKey: LegacyDefaultsKey.followSystem),
            selectedThemeName: userDefaults.string(forKey: LegacyDefaultsKey.selectedTheme) ?? "One Dark",
            lightThemeName: userDefaults.string(forKey: LegacyDefaultsKey.lightTheme) ?? "Paper",
            darkThemeName: userDefaults.string(forKey: LegacyDefaultsKey.darkTheme) ?? "Nord"
        )
    }

    /// Reads legacy `~/.config/otty/config.toml` theme slots when present.
    public static func migrateFromOttyConfig(
        at url: URL,
        resolveThemeName: (String) -> String?,
        isSystemDark: Bool
    ) -> MigratedThemePreferences? {
        guard let rawConfig = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let prefs = parseConfigPreferences(rawConfig)
        let light = prefs.lightThemeName
        let dark = prefs.darkThemeName

        if let light, let dark {
            if light.caseInsensitiveCompare(dark) == .orderedSame {
                let selected = resolveThemeName(light) ?? light
                return MigratedThemePreferences(
                    followSystemAppearance: false,
                    selectedThemeName: selected,
                    lightThemeName: resolveThemeName("Paper") ?? light,
                    darkThemeName: selected
                )
            } else {
                let resolvedLight = resolveThemeName(light) ?? "Paper"
                let resolvedDark = resolveThemeName(dark) ?? "Nord"
                return MigratedThemePreferences(
                    followSystemAppearance: true,
                    selectedThemeName: isSystemDark ? resolvedDark : resolvedLight,
                    lightThemeName: resolvedLight,
                    darkThemeName: resolvedDark
                )
            }
        } else if let single = light ?? dark {
            let selected = resolveThemeName(single) ?? single
            return MigratedThemePreferences(
                followSystemAppearance: false,
                selectedThemeName: selected,
                lightThemeName: resolveThemeName("Paper") ?? single,
                darkThemeName: resolveThemeName("Nord") ?? single
            )
        }

        return nil
    }

    /// Performs one-time preference migration, checking legacy `UserDefaults` first
    /// and falling back to `~/.config/otty/config.toml`.
    public static func migrateInitialPreferences(
        userDefaults: UserDefaults,
        ottyConfigURL: URL,
        resolveThemeName: (String) -> String?,
        isSystemDark: Bool
    ) -> MigratedThemePreferences? {
        if let fromDefaults = migrateFromUserDefaults(userDefaults) {
            return fromDefaults
        }
        return migrateFromOttyConfig(
            at: ottyConfigURL,
            resolveThemeName: resolveThemeName,
            isSystemDark: isSystemDark
        )
    }
}

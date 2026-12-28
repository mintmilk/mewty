import AppKit
import Foundation

public extension Notification.Name {
    static let mewtyThemeDidChange = Notification.Name("dev.mewty.themeDidChange")
}

/// Discovers, resolves, persists, and live-switches Otty themes directly from
/// `~/.config/otty/themes/*.ottytheme` (and `~/.config/mewty/themes/*.ottytheme`),
/// inheriting initial theme slots from `~/.config/otty/config.toml` and optionally
/// following macOS Light/Dark appearance automatically.
@MainActor
public final class ThemeManager {
    public static let shared = ThemeManager()

    private enum DefaultsKey {
        static let hasInitialized = "mewty.theme.initialized.v1"
        static let followSystem = "mewty.theme.followSystemAppearance"
        static let selectedTheme = "mewty.theme.selected"
        static let lightTheme = "mewty.theme.light"
        static let darkTheme = "mewty.theme.dark"
    }

    public private(set) var themes: [MewtyTheme] = []
    public private(set) var activeTheme: MewtyTheme

    public private(set) var followSystemAppearance: Bool = false
    public private(set) var selectedThemeName: String = "One Dark"
    public private(set) var lightThemeName: String = "Paper"
    public private(set) var darkThemeName: String = "Nord"

    public var onThemeChange: ((MewtyTheme) -> Void)?

    public var lightThemes: [MewtyTheme] {
        themes.filter { !$0.isDark }
    }

    public var darkThemes: [MewtyTheme] {
        themes.filter(\.isDark)
    }

    private let themeDirectories: [URL]
    private let ottyConfigURL: URL
    private let defaults: UserDefaults
    private var appearanceObservation: NSKeyValueObservation?
    private let systemIsDarkProvider: () -> Bool

    public init(
        themeDirectories: [URL]? = nil,
        ottyConfigURL: URL? = nil,
        defaults: UserDefaults = .standard,
        observeSystemAppearance: Bool = true,
        systemIsDarkProvider: (() -> Bool)? = nil
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.themeDirectories = themeDirectories ?? [
            home.appendingPathComponent(".config/otty/themes", isDirectory: true),
            home.appendingPathComponent(".config/mewty/themes", isDirectory: true),
        ]
        self.ottyConfigURL = ottyConfigURL
            ?? home.appendingPathComponent(".config/otty/config.toml")
        self.defaults = defaults
        self.systemIsDarkProvider = systemIsDarkProvider ?? Self.detectSystemIsDark

        let loaded = Self.loadThemes(from: self.themeDirectories)
        self.themes = loaded
        self.activeTheme = loaded.first ?? Self.fallbackOneDark

        loadOrBootstrapPreferences()
        self.activeTheme = resolveActiveTheme()

        if observeSystemAppearance {
            startObservingSystemAppearance()
        }
    }

    public func reloadThemes() {
        themes = Self.loadThemes(from: themeDirectories)
        applyResolvedTheme(forceNotify: true)
    }

    /// Selects a theme by name (case-insensitive) and applies it immediately.
    ///
    /// - When `followSystemAppearance` is disabled, sets `selectedThemeName` directly.
    /// - When `followSystemAppearance` is enabled:
    ///   - If `respectAutoSlots` is `true` (e.g. from the Swatch Picker), assigns the
    ///     theme to its matching Light or Dark slot; if the picked theme matches the
    ///     current macOS appearance, it activates right away.
    ///   - If `respectAutoSlots` is `false` (e.g. from the Menu bar), activates the
    ///     chosen theme immediately (switching to fixed mode if its polarity differs
    ///     from current system appearance).
    @discardableResult
    public func selectTheme(named name: String, respectAutoSlots: Bool = false) -> Bool {
        guard let target = findTheme(named: name) else { return false }

        if followSystemAppearance {
            if target.isDark {
                darkThemeName = target.name
                defaults.set(darkThemeName, forKey: DefaultsKey.darkTheme)
            } else {
                lightThemeName = target.name
                defaults.set(lightThemeName, forKey: DefaultsKey.lightTheme)
            }

            let currentlyDark = systemIsDarkProvider()
            if !respectAutoSlots && target.isDark != currentlyDark {
                followSystemAppearance = false
                selectedThemeName = target.name
                defaults.set(false, forKey: DefaultsKey.followSystem)
                defaults.set(selectedThemeName, forKey: DefaultsKey.selectedTheme)
            }
        } else {
            selectedThemeName = target.name
            defaults.set(selectedThemeName, forKey: DefaultsKey.selectedTheme)
            if target.isDark {
                darkThemeName = target.name
                defaults.set(darkThemeName, forKey: DefaultsKey.darkTheme)
            } else {
                lightThemeName = target.name
                defaults.set(lightThemeName, forKey: DefaultsKey.lightTheme)
            }
        }

        defaults.set(true, forKey: DefaultsKey.hasInitialized)
        applyResolvedTheme(forceNotify: false)
        return true
    }

    /// Explicitly assigns either the Light or Dark slot used in Auto Light/Dark mode.
    @discardableResult
    public func setSlotTheme(named name: String, forDark: Bool) -> Bool {
        guard let target = findTheme(named: name) else { return false }
        if forDark {
            darkThemeName = target.name
            defaults.set(darkThemeName, forKey: DefaultsKey.darkTheme)
        } else {
            lightThemeName = target.name
            defaults.set(lightThemeName, forKey: DefaultsKey.lightTheme)
        }
        defaults.set(true, forKey: DefaultsKey.hasInitialized)
        applyResolvedTheme(forceNotify: false)
        return true
    }

    public func setFollowSystemAppearance(_ enabled: Bool) {
        guard followSystemAppearance != enabled else { return }
        followSystemAppearance = enabled
        defaults.set(enabled, forKey: DefaultsKey.followSystem)
        defaults.set(true, forKey: DefaultsKey.hasInitialized)
        applyResolvedTheme(forceNotify: false)
    }

    public func syncWithSystemAppearance() {
        guard followSystemAppearance else { return }
        applyResolvedTheme(forceNotify: false)
    }

    public func findTheme(named name: String) -> MewtyTheme? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        return themes.first {
            $0.name.lowercased() == needle || $0.id.lowercased() == needle
        }
    }

    // MARK: - Preferences Bootstrap

    private func loadOrBootstrapPreferences() {
        if defaults.bool(forKey: DefaultsKey.hasInitialized) {
            followSystemAppearance = defaults.bool(forKey: DefaultsKey.followSystem)
            selectedThemeName = defaults.string(forKey: DefaultsKey.selectedTheme) ?? "One Dark"
            lightThemeName = defaults.string(forKey: DefaultsKey.lightTheme) ?? "Paper"
            darkThemeName = defaults.string(forKey: DefaultsKey.darkTheme) ?? "Nord"
            return
        }

        // First launch: inherit directly from local ~/.config/otty/config.toml when present.
        if let rawConfig = try? String(contentsOf: ottyConfigURL, encoding: .utf8) {
            let prefs = OttyThemeParser.parseConfigPreferences(rawConfig)
            let light = prefs.lightThemeName
            let dark = prefs.darkThemeName

            if let light, let dark {
                if light.caseInsensitiveCompare(dark) == .orderedSame {
                    followSystemAppearance = false
                    selectedThemeName = findTheme(named: light)?.name ?? light
                    lightThemeName = findTheme(named: "Paper")?.name ?? light
                    darkThemeName = selectedThemeName
                } else {
                    followSystemAppearance = true
                    lightThemeName = findTheme(named: light)?.name ?? "Paper"
                    darkThemeName = findTheme(named: dark)?.name ?? "Nord"
                    selectedThemeName = systemIsDarkProvider() ? darkThemeName : lightThemeName
                }
                return
            } else if let single = light ?? dark {
                followSystemAppearance = false
                selectedThemeName = findTheme(named: single)?.name ?? single
                lightThemeName = findTheme(named: "Paper")?.name ?? single
                darkThemeName = findTheme(named: "Nord")?.name ?? single
                return
            }
        }

        // Otty default fallback: Paper (light) + Nord (dark), following system appearance.
        followSystemAppearance = true
        lightThemeName = findTheme(named: "Paper")?.name ?? lightThemes.first?.name ?? "Paper"
        darkThemeName = findTheme(named: "Nord")?.name ?? darkThemes.first?.name ?? "Nord"
        selectedThemeName = systemIsDarkProvider() ? darkThemeName : lightThemeName
    }

    private func resolveActiveTheme() -> MewtyTheme {
        if followSystemAppearance {
            let slotName = systemIsDarkProvider() ? darkThemeName : lightThemeName
            if let match = findTheme(named: slotName) {
                return match
            }
        } else if let match = findTheme(named: selectedThemeName) {
            return match
        }

        if let fallback = findTheme(named: "One Dark") ?? findTheme(named: "Nord") ?? themes.first {
            return fallback
        }
        return Self.fallbackOneDark
    }

    private func applyResolvedTheme(forceNotify: Bool) {
        let next = resolveActiveTheme()
        let changed = next != activeTheme
        activeTheme = next
        guard changed || forceNotify else { return }
        onThemeChange?(next)
        NotificationCenter.default.post(name: .mewtyThemeDidChange, object: self, userInfo: ["theme": next])
    }

    private func startObservingSystemAppearance() {
        // Defer safely so NSApp is available; observe effectiveAppearance changes with zero polling.
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                self?.syncWithSystemAppearance()
            }
        }
    }

    private static func detectSystemIsDark() -> Bool {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        let best = appearance.bestMatch(from: [.darkAqua, .aqua])
        return best == .darkAqua
    }

    // MARK: - Discovery & Embedded Fallbacks

    public nonisolated static func loadThemes(from directories: [URL]) -> [MewtyTheme] {
        var byKey: [String: MewtyTheme] = [:]

        for directory in directories {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls where url.pathExtension.lowercased() == "ottytheme" {
                if let theme = OttyThemeParser.parseFile(at: url) {
                    byKey[theme.name.lowercased()] = theme
                }
            }
        }

        if byKey.isEmpty {
            for fallback in embeddedFallbacks {
                byKey[fallback.name.lowercased()] = fallback
            }
        }

        return byKey.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    public nonisolated static let fallbackOneDark: MewtyTheme = OttyThemeParser.parse(
        """
        [meta]
        name = "One Dark"
        mode = "dark"
        [terminal]
        foreground = "#ABB2BF"
        background = "#282C34"
        palette = [
            "#1E2127", "#E06C75", "#98C379", "#D19A66",
            "#61AFEF", "#C678DD", "#56B6C2", "#ABB2BF",
            "#5C6370", "#E06C75", "#98C379", "#D19A66",
            "#61AFEF", "#C678DD", "#56B6C2", "#FFFFFF",
        ]
        """,
        fallbackID: "one-dark"
    )!

    public nonisolated static let fallbackNord: MewtyTheme = OttyThemeParser.parse(
        """
        [meta]
        name = "Nord"
        mode = "dark"
        [terminal]
        foreground = "#f1f6ff"
        background = "#2E3440"
        cursor = "#E5E9F0"
        cursor-text = "#2E3440"
        selection-foreground = "#2e3440"
        selection-background = "#e5e9f0"
        palette = [
            "#3B4252", "#BF616A", "#A3BE8C", "#EBCB8B",
            "#81A1C1", "#B48EAD", "#88C0D0", "#E5E9F0",
            "#4C566A", "#BF616A", "#A3BE8C", "#EBCB8B",
            "#81A1C1", "#B48EAD", "#8FBCBB", "#ECEFF4",
        ]
        [token]
        foreground = "#E5E9F0"
        secondary = "#C0C7D3"
        tertiary = "#7B8294"
        accent = "#88C0D0"
        success = "#A3BE8C"
        warning = "#EBCB8B"
        danger = "#BF616A"
        [panel]
        background = "#2E3440"
        surface = "#3B4252"
        border = "rgba(255,255,255,0.06)"
        [sidebar]
        background = "#2E3440"
        border-right = "1px solid #434C5E"
        [tab.active]
        background = "#3B4252"
        foreground = "#ECEFF4"
        """,
        fallbackID: "nord"
    )!

    public nonisolated static let fallbackPaper: MewtyTheme = OttyThemeParser.parse(
        """
        [meta]
        name = "Paper"
        mode = "light"
        [terminal]
        foreground = "#1A1A1A"
        background = "#FCFBF9"
        palette = [
            "#1A1A1A", "#A33A3A", "#2B5A38", "#A85A20",
            "#4A7A8A", "#4A3A6A", "#3A7A6A", "#474646",
            "#8C8A80", "#C36A6A", "#6B9A78", "#C88A50",
            "#7A9AAA", "#8A7A9A", "#6ABAAA", "#2F2E2E",
        ]
        [token]
        foreground = "#1A1A1A"
        secondary = "#8C8A80"
        tertiary = "#C1BEB5"
        accent = "#2B5A38"
        [panel]
        background = "#F5F4F0"
        surface = "#FCFBF9"
        border = "#E0DFD5"
        [sidebar]
        background = "#F5F4F0"
        border-right = "1px solid #E0DFD5"
        [tab.active]
        background = "#FFFFFF"
        foreground = "#1A1A1A"
        border = "1px solid #E0DFD5"
        [tab.hover]
        background = "#EBEAE5"
        """,
        fallbackID: "paper"
    )!

    public nonisolated static let embeddedFallbacks: [MewtyTheme] = [
        fallbackNord,
        fallbackOneDark,
        fallbackPaper,
    ]
}

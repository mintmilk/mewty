import AppKit
import Foundation

public extension Notification.Name {
    static let mewtyThemeDidChange = Notification.Name("dev.mewty.themeDidChange")
}

public extension Notification {
    /// Typed accessor for the `MewtyTheme` payload attached to `.mewtyThemeDidChange`.
    var mewtyTheme: MewtyTheme? {
        userInfo?[ThemeManager.themeNotificationUserInfoKey] as? MewtyTheme
    }

    /// Indicates whether the active rendered `MewtyTheme` itself changed (vs only an inactive
    /// auto Light/Dark slot preference changing).
    var mewtyActiveThemeDidChange: Bool {
        (userInfo?[ThemeManager.activeThemeChangedUserInfoKey] as? Bool) ?? true
    }
}

/// Discovers, resolves, persists, and live-switches Mewty themes from
/// `~/.config/mewty/themes` and `~/.config/otty/themes` (`.mewtytheme` and `.ottytheme`),
/// persisting user theme preferences inside `MewtySettings` and optionally following
/// macOS Light/Dark appearance automatically.
@MainActor
public final class ThemeManager {
    public static let shared = ThemeManager()

    public nonisolated static let defaultLightThemeName = "Paper"
    public nonisolated static let defaultDarkThemeName = "Nord"
    public nonisolated static let themeNotificationUserInfoKey = "theme"
    public nonisolated static let activeThemeChangedUserInfoKey = "activeThemeChanged"
    public nonisolated static let supportedFileExtensions: Set<String> = ["mewtytheme", "ottytheme"]

    public let themeDirectories: [URL]

    public private(set) var themes: [MewtyTheme] = []
    public private(set) var activeTheme: MewtyTheme

    public private(set) var followSystemAppearance: Bool = true
    public private(set) var selectedThemeName: String = ThemeManager.defaultDarkThemeName
    public private(set) var lightThemeName: String = ThemeManager.defaultLightThemeName
    public private(set) var darkThemeName: String = ThemeManager.defaultDarkThemeName

    public var lightThemes: [MewtyTheme] {
        themes.filter { !$0.isDark }
    }

    public var darkThemes: [MewtyTheme] {
        themes.filter(\.isDark)
    }

    private let settings: MewtySettings
    private let userDefaults: UserDefaults
    private let ottyConfigURL: URL
    private let systemIsDarkProvider: () -> Bool
    private var reloadGeneration: UInt64 = 0
    private var isPersistingToSettings = false

    private nonisolated(unsafe) var appearanceObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var launchObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var settingsObserver: (any NSObjectProtocol)?

    public init(
        themeDirectories: [URL]? = nil,
        settings: MewtySettings = .shared,
        userDefaults: UserDefaults = .standard,
        ottyConfigURL: URL? = nil,
        observeSystemAppearance: Bool = true,
        systemIsDarkProvider: (() -> Bool)? = nil
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.themeDirectories = themeDirectories ?? [
            home.appendingPathComponent(".config/otty/themes", isDirectory: true),
            home.appendingPathComponent(".config/mewty/themes", isDirectory: true),
        ]
        self.settings = settings
        self.userDefaults = userDefaults
        self.ottyConfigURL = ottyConfigURL ?? OttyThemeMigrator.defaultConfigURL(homeDirectory: home)
        self.systemIsDarkProvider = systemIsDarkProvider ?? Self.detectSystemIsDark

        let loaded = Self.loadThemes(from: self.themeDirectories)
        self.themes = loaded
        self.activeTheme = loaded.first ?? Self.fallbackNord

        loadOrBootstrapPreferences()
        self.activeTheme = resolveActiveTheme()

        self.settingsObserver = NotificationCenter.default.addObserver(
            forName: .mewtySettingsDidChange,
            object: settings,
            queue: nil
        ) { [weak self] _ in
            guard let manager = self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    manager.syncPreferencesFromSettings()
                }
            } else {
                Task { @MainActor [weak manager] in
                    manager?.syncPreferencesFromSettings()
                }
            }
        }

        if observeSystemAppearance {
            startObservingSystemAppearance()
        }
    }

    deinit {
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        if let launchObserver {
            NotificationCenter.default.removeObserver(launchObserver)
            self.launchObserver = nil
        }
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
    }

    /// Returns the preferred user themes directory for "Open Themes Folder" actions without
    /// duplicating `~/.config/mewty/themes` vs `~/.config/otty/themes` resolution in UI code.
    public func primaryUserThemesDirectory() -> URL {
        let fm = FileManager.default
        // Check from highest-precedence (Mewty) back to legacy (Otty).
        for directory in themeDirectories.reversed() {
            if fm.fileExists(atPath: directory.path) {
                return directory
            }
        }
        if let preferred = themeDirectories.last {
            return preferred
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/themes", isDirectory: true)
    }

    public func reloadThemes() {
        reloadGeneration &+= 1
        themes = Self.loadThemes(from: themeDirectories)
        reconcileAndApplyAfterReload()
    }

    /// Scans and parses theme files off `@MainActor`, then updates active state on `@MainActor`.
    public func reloadThemesAsync() async {
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let directories = themeDirectories
        let loaded = await Task.detached(priority: .userInitiated) {
            Self.loadThemes(from: directories)
        }.value
        guard generation == reloadGeneration else { return }
        themes = loaded
        reconcileAndApplyAfterReload()
    }

    /// Selects a theme by name (case-insensitive) and applies it immediately.
    ///
    /// - When `followSystemAppearance` is disabled, updates ONLY `selectedThemeName`
    ///   without overwriting the saved Light/Dark auto slots.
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

        let previousFollow = followSystemAppearance
        let previousSelected = selectedThemeName
        let previousLight = lightThemeName
        let previousDark = darkThemeName

        if followSystemAppearance {
            if target.isDark {
                darkThemeName = target.name
            } else {
                lightThemeName = target.name
            }

            let currentlyDark = systemIsDarkProvider()
            if !respectAutoSlots && target.isDark != currentlyDark {
                followSystemAppearance = false
                selectedThemeName = target.name
            }
        } else {
            selectedThemeName = target.name
        }

        let preferencesChanged = followSystemAppearance != previousFollow
            || selectedThemeName != previousSelected
            || lightThemeName != previousLight
            || darkThemeName != previousDark

        applyResolvedTheme(
            forceNotify: false,
            persist: true,
            preferencesChanged: preferencesChanged
        )
        return true
    }

    /// Explicitly assigns either the Light or Dark slot used in Auto Light/Dark mode.
    @discardableResult
    public func setSlotTheme(named name: String, forDark: Bool) -> Bool {
        guard let target = findTheme(named: name) else { return false }
        let previousLight = lightThemeName
        let previousDark = darkThemeName
        if forDark {
            darkThemeName = target.name
        } else {
            lightThemeName = target.name
        }
        let preferencesChanged = (lightThemeName != previousLight) || (darkThemeName != previousDark)
        applyResolvedTheme(
            forceNotify: false,
            persist: true,
            preferencesChanged: preferencesChanged
        )
        return true
    }

    public func setFollowSystemAppearance(_ enabled: Bool) {
        guard followSystemAppearance != enabled else { return }
        followSystemAppearance = enabled
        // Keep the currently visible active theme pinned when disabling Auto Light/Dark
        // so turning off system following never abruptly jumps to a stale fixed selection.
        if !enabled {
            selectedThemeName = activeTheme.name
        }
        applyResolvedTheme(forceNotify: false, persist: true, preferencesChanged: true)
    }

    public func syncWithSystemAppearance() {
        guard followSystemAppearance else { return }
        applyResolvedTheme(forceNotify: false, persist: false)
    }

    public func findTheme(named name: String) -> MewtyTheme? {
        Self.findTheme(named: name, in: themes)
    }

    public nonisolated static func findTheme(named name: String, in themes: [MewtyTheme]) -> MewtyTheme? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        return themes.first {
            $0.name.lowercased() == needle || $0.id.lowercased() == needle
        }
    }

    // MARK: - Preferences Bootstrap & Persistence

    private func loadOrBootstrapPreferences() {
        let stored = settings.values
        if stored.hasInitializedThemePreferences {
            followSystemAppearance = stored.themeFollowsSystem
            selectedThemeName = stored.selectedThemeName
            lightThemeName = stored.lightThemeName
            darkThemeName = stored.darkThemeName
            return
        }

        let availableThemes = themes
        if let migrated = OttyThemeMigrator.migrateInitialPreferences(
            userDefaults: userDefaults,
            ottyConfigURL: ottyConfigURL,
            resolveThemeName: { name in Self.findTheme(named: name, in: availableThemes)?.name },
            isSystemDark: systemIsDarkProvider()
        ) {
            followSystemAppearance = migrated.followSystemAppearance
            selectedThemeName = migrated.selectedThemeName
            lightThemeName = migrated.lightThemeName
            darkThemeName = migrated.darkThemeName
        } else {
            // Fresh install default: Paper (light) + Nord (dark), following system appearance.
            applyFreshInstallDefaults()
        }

        persistPreferencesToSettings()
    }

    private func applyFreshInstallDefaults() {
        followSystemAppearance = true
        lightThemeName = findTheme(named: Self.defaultLightThemeName)?.name
            ?? lightThemes.first?.name
            ?? Self.defaultLightThemeName
        darkThemeName = findTheme(named: Self.defaultDarkThemeName)?.name
            ?? findTheme(named: "One Dark")?.name
            ?? darkThemes.first?.name
            ?? Self.defaultDarkThemeName
        selectedThemeName = systemIsDarkProvider() ? darkThemeName : lightThemeName
    }

    /// Re-syncs theme preferences whenever `MewtySettings` updates externally (e.g. `⌘⇧,`
    /// `reloadFromDisk()` after hand-editing `settings.json`, or `resetToDefaults()`).
    private func syncPreferencesFromSettings() {
        guard !isPersistingToSettings else { return }
        let stored = settings.values

        let previousFollow = followSystemAppearance
        let previousSelected = selectedThemeName
        let previousLight = lightThemeName
        let previousDark = darkThemeName
        var shouldPersist = false

        if stored.hasInitializedThemePreferences {
            followSystemAppearance = stored.themeFollowsSystem
            selectedThemeName = stored.selectedThemeName
            lightThemeName = stored.lightThemeName
            darkThemeName = stored.darkThemeName
        } else {
            applyFreshInstallDefaults()
            shouldPersist = true
        }

        let preferencesChanged = followSystemAppearance != previousFollow
            || selectedThemeName != previousSelected
            || lightThemeName != previousLight
            || darkThemeName != previousDark

        applyResolvedTheme(
            forceNotify: false,
            persist: shouldPersist,
            preferencesChanged: preferencesChanged
        )
    }

    private func persistPreferencesToSettings() {
        let follow = followSystemAppearance
        let selected = selectedThemeName
        let light = lightThemeName
        let dark = darkThemeName
        isPersistingToSettings = true
        defer { isPersistingToSettings = false }
        settings.update { values in
            values.themeFollowsSystem = follow
            values.selectedThemeName = selected
            values.lightThemeName = light
            values.darkThemeName = dark
            values.hasInitializedThemePreferences = true
        }
    }

    private func reconcileAndApplyAfterReload() {
        var didReconcile = false
        let fallback = resolveActiveTheme()

        if !followSystemAppearance, findTheme(named: selectedThemeName) == nil {
            selectedThemeName = fallback.name
            didReconcile = true
        }
        if followSystemAppearance {
            if findTheme(named: lightThemeName) == nil {
                lightThemeName = findTheme(named: Self.defaultLightThemeName)?.name
                    ?? lightThemes.first?.name
                    ?? fallback.name
                didReconcile = true
            }
            if findTheme(named: darkThemeName) == nil {
                darkThemeName = findTheme(named: Self.defaultDarkThemeName)?.name
                    ?? findTheme(named: "One Dark")?.name
                    ?? darkThemes.first?.name
                    ?? fallback.name
                didReconcile = true
            }
            if findTheme(named: selectedThemeName) == nil {
                selectedThemeName = fallback.name
                didReconcile = true
            }
        }

        applyResolvedTheme(forceNotify: true, persist: didReconcile)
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

        if let fallback = findTheme(named: Self.defaultDarkThemeName)
            ?? findTheme(named: "One Dark")
            ?? themes.first
        {
            return fallback
        }
        return Self.fallbackNord
    }

    private func applyResolvedTheme(
        forceNotify: Bool,
        persist: Bool,
        preferencesChanged: Bool = false
    ) {
        let next = resolveActiveTheme()
        let changed = next != activeTheme
        activeTheme = next

        if persist {
            persistPreferencesToSettings()
        }

        guard changed || preferencesChanged || forceNotify else { return }
        NotificationCenter.default.post(
            name: .mewtyThemeDidChange,
            object: self,
            userInfo: [
                Self.themeNotificationUserInfoKey: next,
                Self.activeThemeChangedUserInfoKey: changed || forceNotify,
            ]
        )
    }

    // MARK: - System Appearance Observation

    private func startObservingSystemAppearance() {
        if let app = NSApp {
            attachAppearanceObserver(to: app)
            return
        }

        // Do not force-initialize NSApplication.shared prematurely; defer until launch completes.
        launchObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let observer = self.launchObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.launchObserver = nil
                }
                if let app = NSApp {
                    self.attachAppearanceObserver(to: app)
                    self.syncWithSystemAppearance()
                }
            }
        }
    }

    private func attachAppearanceObserver(to app: NSApplication) {
        appearanceObservation?.invalidate()
        appearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncWithSystemAppearance()
            }
        }
    }

    private static func detectSystemIsDark() -> Bool {
        if let appearance = NSApp?.effectiveAppearance {
            return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    // MARK: - Discovery & Embedded Fallbacks

    public nonisolated static func loadThemes(from directories: [URL]) -> [MewtyTheme] {
        // Always seed built-in fallbacks first so core themes remain available even if
        // user theme directories contain only a single custom file.
        var byKey: [String: MewtyTheme] = [:]
        for fallback in embeddedFallbacks {
            byKey[fallback.name.lowercased()] = fallback
        }

        for directory in directories {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            // Sort deterministically: `.ottytheme` before `.mewtytheme` (so Mewty overrides legacy),
            // and lexicographically by filename within each extension.
            let themeURLs = urls
                .filter { supportedFileExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { lhs, rhs in
                    let lhsPriority = lhs.pathExtension.lowercased() == "mewtytheme" ? 1 : 0
                    let rhsPriority = rhs.pathExtension.lowercased() == "mewtytheme" ? 1 : 0
                    if lhsPriority != rhsPriority {
                        return lhsPriority < rhsPriority
                    }
                    let lhsName = lhs.lastPathComponent
                    let rhsName = rhs.lastPathComponent
                    let cmp = lhsName.localizedStandardCompare(rhsName)
                    if cmp != .orderedSame {
                        return cmp == .orderedAscending
                    }
                    return lhsName < rhsName
                }

            for url in themeURLs {
                if let theme = ThemeParser.parseFile(at: url) {
                    byKey[theme.name.lowercased()] = theme
                }
            }
        }

        let sorted = byKey.values.sorted {
            let cmp = $0.name.localizedStandardCompare($1.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return $0.id < $1.id
        }

        // Guarantee globally unique IDs even if two distinct theme names slugify identically.
        var usedIDs = Set<String>()
        var deduplicated: [MewtyTheme] = []
        deduplicated.reserveCapacity(sorted.count)
        for theme in sorted {
            if usedIDs.insert(theme.id).inserted {
                deduplicated.append(theme)
            } else {
                var suffix = 2
                var candidate = "\(theme.id)-\(suffix)"
                while !usedIDs.insert(candidate).inserted {
                    suffix += 1
                    candidate = "\(theme.id)-\(suffix)"
                }
                deduplicated.append(theme.withID(candidate))
            }
        }
        return deduplicated
    }

    public nonisolated static let fallbackOneDark: MewtyTheme = {
        let termBg = MewtyColor(r8: 0x28, g8: 0x2C, b8: 0x34)
        let termFg = MewtyColor(r8: 0xAB, g8: 0xB2, b8: 0xBF)
        let palette = ThemeDefaults.darkANSIPalette
        let panelBg = termBg.blended(withFraction: 0.14, of: .black)
        let panelSurface = panelBg.blended(withFraction: 0.07, of: .white)
        let panelBorder = MewtyColor.white.withAlpha(0.09)
        let secondary = termFg.blended(withFraction: 0.36, of: termBg)
        let tertiary = termFg.blended(withFraction: 0.58, of: termBg)
        let accent = palette[4]

        return MewtyTheme(
            metadata: .init(id: "one-dark", name: "One Dark", isDark: true),
            terminal: .init(
                background: termBg,
                foreground: termFg,
                palette: palette
            ),
            chrome: .init(
                windowBackground: termBg,
                sidebarBackground: panelBg,
                detailsBackground: panelBg,
                sidebarDivider: panelBorder,
                detailsDivider: panelBorder,
                panelBackground: panelBg,
                panelSurface: panelSurface,
                panelBorder: panelBorder
            ),
            semantic: .init(
                foreground: termFg,
                secondary: secondary,
                tertiary: tertiary,
                accent: accent,
                success: palette[2],
                warning: palette[3],
                danger: palette[1]
            ),
            tabs: .init(
                foreground: secondary,
                activeBackground: MewtyColor.white.withAlpha(0.11),
                activeForeground: termFg,
                hoverBackground: MewtyColor.white.withAlpha(0.055),
                cornerRadius: 6,
                indicator: .none,
                indicatorColor: accent,
                indicatorSize: 3,
                activeWeight: 500
            ),
            container: .flush
        )
    }()

    public nonisolated static let fallbackNord: MewtyTheme = {
        let termBg = MewtyColor(r8: 0x2E, g8: 0x34, b8: 0x40)
        let termFg = MewtyColor(r8: 0xF1, g8: 0xF6, b8: 0xFF)
        let cursor = MewtyColor(r8: 0xE5, g8: 0xE9, b8: 0xF0)
        let surface = MewtyColor(r8: 0x3B, g8: 0x42, b8: 0x52)
        let divider = MewtyColor(r8: 0x43, g8: 0x4C, b8: 0x5E)
        let accent = MewtyColor(r8: 0x88, g8: 0xC0, b8: 0xD0)
        let secondary = MewtyColor(r8: 0xC0, g8: 0xC7, b8: 0xD3)
        let palette: [MewtyColor] = [
            surface,
            MewtyColor(r8: 0xBF, g8: 0x61, b8: 0x6A),
            MewtyColor(r8: 0xA3, g8: 0xBE, b8: 0x8C),
            MewtyColor(r8: 0xEB, g8: 0xCB, b8: 0x8B),
            MewtyColor(r8: 0x81, g8: 0xA1, b8: 0xC1),
            MewtyColor(r8: 0xB4, g8: 0x8E, b8: 0xAD),
            accent,
            cursor,
            MewtyColor(r8: 0x4C, g8: 0x56, b8: 0x6A),
            MewtyColor(r8: 0xBF, g8: 0x61, b8: 0x6A),
            MewtyColor(r8: 0xA3, g8: 0xBE, b8: 0x8C),
            MewtyColor(r8: 0xEB, g8: 0xCB, b8: 0x8B),
            MewtyColor(r8: 0x81, g8: 0xA1, b8: 0xC1),
            MewtyColor(r8: 0xB4, g8: 0x8E, b8: 0xAD),
            MewtyColor(r8: 0x8F, g8: 0xBC, b8: 0xBB),
            MewtyColor(r8: 0xEC, g8: 0xEF, b8: 0xF4),
        ]

        return MewtyTheme(
            metadata: .init(id: "nord", name: "Nord", isDark: true),
            terminal: .init(
                background: termBg,
                foreground: termFg,
                palette: palette,
                cursor: cursor,
                cursorText: termBg,
                selectionBackground: cursor,
                selectionForeground: termBg
            ),
            chrome: .init(
                windowBackground: termBg,
                sidebarBackground: termBg,
                detailsBackground: termBg,
                sidebarDivider: divider,
                detailsDivider: divider,
                panelBackground: termBg,
                panelSurface: surface,
                panelBorder: MewtyColor.white.withAlpha(0.06)
            ),
            semantic: .init(
                foreground: cursor,
                secondary: secondary,
                tertiary: MewtyColor(r8: 0x7B, g8: 0x82, b8: 0x94),
                accent: accent,
                success: MewtyColor(r8: 0xA3, g8: 0xBE, b8: 0x8C),
                warning: MewtyColor(r8: 0xEB, g8: 0xCB, b8: 0x8B),
                danger: MewtyColor(r8: 0xBF, g8: 0x61, b8: 0x6A)
            ),
            tabs: .init(
                foreground: secondary,
                activeBackground: surface,
                activeForeground: MewtyColor(r8: 0xEC, g8: 0xEF, b8: 0xF4),
                hoverBackground: MewtyColor.white.withAlpha(0.055),
                cornerRadius: 6,
                indicator: .none,
                indicatorColor: accent,
                indicatorSize: 3,
                activeWeight: 500
            ),
            container: .flush
        )
    }()

    public nonisolated static let fallbackPaper: MewtyTheme = {
        let termBg = MewtyColor(r8: 0xFC, g8: 0xFB, b8: 0xF9)
        let termFg = MewtyColor(r8: 0x1A, g8: 0x1A, b8: 0x1A)
        let palette = ThemeDefaults.lightANSIPalette
        let sidebarBg = MewtyColor(r8: 0xF5, g8: 0xF4, b8: 0xF0)
        let border = MewtyColor(r8: 0xE0, g8: 0xDF, b8: 0xD5)
        let secondary = MewtyColor(r8: 0x8C, g8: 0x8A, b8: 0x80)
        let accent = MewtyColor(r8: 0x2B, g8: 0x5A, b8: 0x38)

        return MewtyTheme(
            metadata: .init(id: "paper", name: "Paper", isDark: false),
            terminal: .init(
                background: termBg,
                foreground: termFg,
                palette: palette
            ),
            chrome: .init(
                windowBackground: termBg,
                sidebarBackground: sidebarBg,
                detailsBackground: sidebarBg,
                sidebarDivider: border,
                detailsDivider: border,
                panelBackground: sidebarBg,
                panelSurface: termBg,
                panelBorder: border
            ),
            semantic: .init(
                foreground: termFg,
                secondary: secondary,
                tertiary: MewtyColor(r8: 0xC1, g8: 0xBE, b8: 0xB5),
                accent: accent,
                success: palette[2],
                warning: palette[3],
                danger: palette[1]
            ),
            tabs: .init(
                foreground: secondary,
                activeBackground: .white,
                activeForeground: termFg,
                activeBorder: border,
                hoverBackground: MewtyColor(r8: 0xEB, g8: 0xEA, b8: 0xE5),
                cornerRadius: 6,
                indicator: .none,
                indicatorColor: accent,
                indicatorSize: 3,
                activeWeight: 500
            ),
            container: .flush
        )
    }()

    public nonisolated static let embeddedFallbacks: [MewtyTheme] = [
        fallbackNord,
        fallbackOneDark,
        fallbackPaper,
    ]
}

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

/// Discovers, resolves, persists, and live-switches Mewty's built-in solid themes and
/// optional user `~/.config/mewty/themes/*.mewtytheme` overrides, using `MewtySettings`
/// as the single source of truth for theme slot preferences.
@MainActor
public final class ThemeManager {
    public static let shared = ThemeManager()

    public nonisolated static let defaultLightThemeName = "Paper"
    public nonisolated static let defaultDarkThemeName = "Nord"
    public nonisolated static let themeNotificationUserInfoKey = "theme"
    public nonisolated static let activeThemeChangedUserInfoKey = "activeThemeChanged"
    public nonisolated static let supportedFileExtensions: Set<String> = ["mewtytheme"]

    public let themeDirectories: [URL]

    public private(set) var themes: [MewtyTheme] = []
    public private(set) var activeTheme: MewtyTheme

    // Single source of truth: delegate slot preferences directly to `settings.values`.
    public var followSystemAppearance: Bool { settings.values.themeFollowsSystem }
    public var selectedThemeName: String { settings.values.selectedThemeName }
    public var lightThemeName: String { settings.values.lightThemeName }
    public var darkThemeName: String { settings.values.darkThemeName }

    public var lightThemes: [MewtyTheme] {
        themes.filter { !$0.isDark }
    }

    public var darkThemes: [MewtyTheme] {
        themes.filter(\.isDark)
    }

    private let settings: MewtySettings
    private let systemIsDarkProvider: () -> Bool
    private var reloadGeneration: UInt64 = 0
    private var isMutatingSettings = false

    private nonisolated(unsafe) var appearanceObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var launchObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var settingsObserver: (any NSObjectProtocol)?

    public init(
        themeDirectories: [URL]? = nil,
        settings: MewtySettings = .shared,
        observeSystemAppearance: Bool = true,
        systemIsDarkProvider: (() -> Bool)? = nil
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.themeDirectories = themeDirectories ?? [
            home.appendingPathComponent(".config/mewty/themes", isDirectory: true),
        ]
        self.settings = settings
        self.systemIsDarkProvider = systemIsDarkProvider ?? Self.detectSystemIsDark

        let loaded = Self.loadThemes(from: self.themeDirectories)
        self.themes = loaded
        self.activeTheme = loaded.first ?? Self.fallbackNord

        bootstrapPreferencesIfNeeded()
        self.activeTheme = resolveActiveTheme()

        self.settingsObserver = NotificationCenter.default.addObserver(
            forName: .mewtySettingsDidChange,
            object: settings,
            queue: nil
        ) { [weak self] _ in
            guard let manager = self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    manager.syncAfterExternalSettingsChange()
                }
            } else {
                Task { @MainActor [weak manager] in
                    manager?.syncAfterExternalSettingsChange()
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

    /// Always returns Mewty's own user themes directory (`~/.config/mewty/themes`).
    public func primaryUserThemesDirectory() -> URL {
        themeDirectories.last ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/themes", isDirectory: true)
    }

    public func reloadThemes() {
        reloadGeneration &+= 1
        themes = Self.loadThemes(from: themeDirectories)
        reconcileAndApplyAfterReload()
    }

    /// Scans and parses `.mewtytheme` files off `@MainActor`, then updates active state on `@MainActor`.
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
    @discardableResult
    public func selectTheme(named name: String, respectAutoSlots: Bool = false) -> Bool {
        guard let target = findTheme(named: name) else { return false }

        var nextFollow = followSystemAppearance
        var nextSelected = selectedThemeName
        var nextLight = lightThemeName
        var nextDark = darkThemeName

        if nextFollow {
            if target.isDark {
                nextDark = target.name
            } else {
                nextLight = target.name
            }

            let currentlyDark = systemIsDarkProvider()
            if !respectAutoSlots && target.isDark != currentlyDark {
                nextFollow = false
                nextSelected = target.name
            }
        } else {
            nextSelected = target.name
        }

        let preferencesChanged = nextFollow != followSystemAppearance
            || nextSelected != selectedThemeName
            || nextLight != lightThemeName
            || nextDark != darkThemeName

        if preferencesChanged {
            mutateThemeSettings { values in
                values.themeFollowsSystem = nextFollow
                values.selectedThemeName = nextSelected
                values.lightThemeName = nextLight
                values.darkThemeName = nextDark
                values.hasInitializedThemePreferences = true
            }
        }

        applyResolvedTheme(forceNotify: false, preferencesChanged: preferencesChanged)
        return true
    }

    /// Explicitly assigns either the Light or Dark slot used in Auto Light/Dark mode.
    @discardableResult
    public func setSlotTheme(named name: String, forDark: Bool) -> Bool {
        guard let target = findTheme(named: name) else { return false }
        let preferencesChanged = forDark
            ? (darkThemeName != target.name)
            : (lightThemeName != target.name)

        if preferencesChanged {
            mutateThemeSettings { values in
                if forDark {
                    values.darkThemeName = target.name
                } else {
                    values.lightThemeName = target.name
                }
                values.hasInitializedThemePreferences = true
            }
        }

        applyResolvedTheme(forceNotify: false, preferencesChanged: preferencesChanged)
        return true
    }

    public func setFollowSystemAppearance(_ enabled: Bool) {
        guard followSystemAppearance != enabled else { return }
        let pinnedSelection = enabled ? selectedThemeName : activeTheme.name
        mutateThemeSettings { values in
            values.themeFollowsSystem = enabled
            values.selectedThemeName = pinnedSelection
            values.hasInitializedThemePreferences = true
        }
        applyResolvedTheme(forceNotify: false, preferencesChanged: true)
    }

    public func syncWithSystemAppearance() {
        guard followSystemAppearance else { return }
        applyResolvedTheme(forceNotify: false, preferencesChanged: false)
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

    // MARK: - Preferences Bootstrap & Sync

    private func bootstrapPreferencesIfNeeded() {
        guard !settings.values.hasInitializedThemePreferences else { return }
        let light = resolvedDefaultLightName()
        let dark = resolvedDefaultDarkName()
        let selected = systemIsDarkProvider() ? dark : light
        mutateThemeSettings { values in
            values.themeFollowsSystem = true
            values.lightThemeName = light
            values.darkThemeName = dark
            values.selectedThemeName = selected
            values.hasInitializedThemePreferences = true
        }
    }

    private func resolvedDefaultLightName() -> String {
        findTheme(named: Self.defaultLightThemeName)?.name
            ?? lightThemes.first?.name
            ?? Self.defaultLightThemeName
    }

    private func resolvedDefaultDarkName() -> String {
        findTheme(named: Self.defaultDarkThemeName)?.name
            ?? findTheme(named: "One Dark")?.name
            ?? darkThemes.first?.name
            ?? Self.defaultDarkThemeName
    }

    /// Re-syncs active theme whenever `MewtySettings` updates externally (e.g. `reloadFromDisk()`
    /// or `resetToDefaults()`), without triggering a redundant second write/notification.
    private func syncAfterExternalSettingsChange() {
        guard !isMutatingSettings else { return }
        applyResolvedTheme(forceNotify: false, preferencesChanged: true)
    }

    private func mutateThemeSettings(_ mutate: (inout MewtySettingsValues) -> Void) {
        isMutatingSettings = true
        defer { isMutatingSettings = false }
        settings.update(mutate)
    }

    private func reconcileAndApplyAfterReload() {
        let fallback = resolveActiveTheme()
        var nextSelected = selectedThemeName
        var nextLight = lightThemeName
        var nextDark = darkThemeName
        var didReconcile = false

        if !followSystemAppearance, findTheme(named: nextSelected) == nil {
            nextSelected = fallback.name
            didReconcile = true
        }
        if followSystemAppearance {
            if findTheme(named: nextLight) == nil {
                nextLight = resolvedDefaultLightName()
                didReconcile = true
            }
            if findTheme(named: nextDark) == nil {
                nextDark = resolvedDefaultDarkName()
                didReconcile = true
            }
            if findTheme(named: nextSelected) == nil {
                nextSelected = fallback.name
                didReconcile = true
            }
        }

        if didReconcile {
            mutateThemeSettings { values in
                values.selectedThemeName = nextSelected
                values.lightThemeName = nextLight
                values.darkThemeName = nextDark
                values.hasInitializedThemePreferences = true
            }
        }

        applyResolvedTheme(forceNotify: true, preferencesChanged: didReconcile)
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
        preferencesChanged: Bool
    ) {
        let next = resolveActiveTheme()
        let changed = next != activeTheme
        activeTheme = next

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

    // MARK: - Discovery & Built-in Solid Themes

    public nonisolated static func loadThemes(from directories: [URL]) -> [MewtyTheme] {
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

            let themeURLs = urls
                .filter { supportedFileExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { lhs, rhs in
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

    private nonisolated static func makeSolidDarkTheme(
        id: String,
        name: String,
        description: String,
        background: MewtyColor,
        foreground: MewtyColor,
        palette: [MewtyColor],
        cursor: MewtyColor? = nil,
        sidebarBackground: MewtyColor? = nil,
        accent: MewtyColor? = nil
    ) -> MewtyTheme {
        let panelBg = sidebarBackground ?? background.blended(withFraction: 0.14, of: .black)
        let panelSurface = panelBg.blended(withFraction: 0.07, of: .white)
        let panelBorder = MewtyColor.white.withAlpha(0.09)
        let secondary = foreground.blended(withFraction: 0.36, of: background)
        let tertiary = foreground.blended(withFraction: 0.58, of: background)
        let resolvedAccent = accent ?? palette[4]

        return MewtyTheme(
            metadata: .init(id: id, name: name, description: description, isDark: true),
            terminal: .init(
                background: background,
                foreground: foreground,
                palette: palette,
                cursor: cursor,
                cursorText: cursor != nil ? background : nil,
                selectionBackground: cursor,
                selectionForeground: cursor != nil ? background : nil
            ),
            chrome: .init(
                windowBackground: background,
                sidebarBackground: panelBg,
                detailsBackground: panelBg,
                sidebarDivider: panelBorder,
                detailsDivider: panelBorder,
                panelBackground: panelBg,
                panelSurface: panelSurface,
                panelBorder: panelBorder
            ),
            semantic: .init(
                foreground: foreground,
                secondary: secondary,
                tertiary: tertiary,
                accent: resolvedAccent,
                success: palette[2],
                warning: palette[3],
                danger: palette[1]
            ),
            tabs: .init(
                foreground: secondary,
                activeBackground: MewtyColor.white.withAlpha(0.11),
                activeForeground: foreground,
                hoverBackground: MewtyColor.white.withAlpha(0.055),
                cornerRadius: 6,
                indicator: .none,
                indicatorColor: resolvedAccent,
                indicatorSize: 3,
                activeWeight: 500
            )
        )
    }

    public nonisolated static let fallbackOneDark: MewtyTheme = makeSolidDarkTheme(
        id: "one-dark",
        name: "One Dark",
        description: "Balanced slate dark palette with crisp syntax contrast.",
        background: MewtyColor(r8: 0x28, g8: 0x2C, b8: 0x34),
        foreground: MewtyColor(r8: 0xAB, g8: 0xB2, b8: 0xBF),
        palette: ThemeDefaults.darkANSIPalette
    )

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
            metadata: .init(id: "nord", name: "Nord", description: "Arctic, north-bluish solid dark palette.", isDark: true),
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
            )
        )
    }()

    public nonisolated static let fallbackTokyoNight: MewtyTheme = makeSolidDarkTheme(
        id: "tokyo-night",
        name: "Tokyo Night",
        description: "Deep indigo night theme with luminous accents.",
        background: MewtyColor(r8: 0x1A, g8: 0x1B, b8: 0x26),
        foreground: MewtyColor(r8: 0xC0, g8: 0xCA, b8: 0xF5),
        palette: [
            MewtyColor(r8: 0x15, g8: 0x16, b8: 0x1E),
            MewtyColor(r8: 0xF7, g8: 0x76, b8: 0x8E),
            MewtyColor(r8: 0x9E, g8: 0xCE, b8: 0x6A),
            MewtyColor(r8: 0xE0, g8: 0xAF, b8: 0x68),
            MewtyColor(r8: 0x7A, g8: 0xA2, b8: 0xF7),
            MewtyColor(r8: 0xBB, g8: 0x9A, b8: 0xF7),
            MewtyColor(r8: 0x7D, g8: 0xCF, b8: 0xFF),
            MewtyColor(r8: 0xA9, g8: 0xB1, b8: 0xD6),
            MewtyColor(r8: 0x41, g8: 0x48, b8: 0x68),
            MewtyColor(r8: 0xF7, g8: 0x76, b8: 0x8E),
            MewtyColor(r8: 0x9E, g8: 0xCE, b8: 0x6A),
            MewtyColor(r8: 0xE0, g8: 0xAF, b8: 0x68),
            MewtyColor(r8: 0x7A, g8: 0xA2, b8: 0xF7),
            MewtyColor(r8: 0xBB, g8: 0x9A, b8: 0xF7),
            MewtyColor(r8: 0x7D, g8: 0xCF, b8: 0xFF),
            MewtyColor(r8: 0xC0, g8: 0xCA, b8: 0xF5),
        ],
        cursor: MewtyColor(r8: 0xC0, g8: 0xCA, b8: 0xF5),
        sidebarBackground: MewtyColor(r8: 0x16, g8: 0x16, b8: 0x1E),
        accent: MewtyColor(r8: 0x7A, g8: 0xA2, b8: 0xF7)
    )

    public nonisolated static let fallbackCatppuccinMocha: MewtyTheme = makeSolidDarkTheme(
        id: "catppuccin-mocha",
        name: "Catppuccin Mocha",
        description: "Warm pastel dark palette for long coding sessions.",
        background: MewtyColor(r8: 0x1E, g8: 0x1E, b8: 0x2E),
        foreground: MewtyColor(r8: 0xCD, g8: 0xD6, b8: 0xF4),
        palette: [
            MewtyColor(r8: 0x45, g8: 0x47, b8: 0x5A),
            MewtyColor(r8: 0xF3, g8: 0x8B, b8: 0xA8),
            MewtyColor(r8: 0xA6, g8: 0xE3, b8: 0xA1),
            MewtyColor(r8: 0xF9, g8: 0xE2, b8: 0xAF),
            MewtyColor(r8: 0x89, g8: 0xB4, b8: 0xFA),
            MewtyColor(r8: 0xF5, g8: 0xC2, b8: 0xE7),
            MewtyColor(r8: 0x94, g8: 0xE2, b8: 0xD5),
            MewtyColor(r8: 0xBA, g8: 0xC2, b8: 0xDE),
            MewtyColor(r8: 0x58, g8: 0x5B, b8: 0x70),
            MewtyColor(r8: 0xF3, g8: 0x8B, b8: 0xA8),
            MewtyColor(r8: 0xA6, g8: 0xE3, b8: 0xA1),
            MewtyColor(r8: 0xF9, g8: 0xE2, b8: 0xAF),
            MewtyColor(r8: 0x89, g8: 0xB4, b8: 0xFA),
            MewtyColor(r8: 0xF5, g8: 0xC2, b8: 0xE7),
            MewtyColor(r8: 0x94, g8: 0xE2, b8: 0xD5),
            MewtyColor(r8: 0xA6, g8: 0xAD, b8: 0xC8),
        ],
        cursor: MewtyColor(r8: 0xF5, g8: 0xE0, b8: 0xDC),
        sidebarBackground: MewtyColor(r8: 0x18, g8: 0x18, b8: 0x25),
        accent: MewtyColor(r8: 0x89, g8: 0xB4, b8: 0xFA)
    )

    public nonisolated static let fallbackPaper: MewtyTheme = {
        let termBg = MewtyColor(r8: 0xFC, g8: 0xFB, b8: 0xF9)
        let termFg = MewtyColor(r8: 0x1A, g8: 0x1A, b8: 0x1A)
        let palette = ThemeDefaults.lightANSIPalette
        let sidebarBg = MewtyColor(r8: 0xF5, g8: 0xF4, b8: 0xF0)
        let border = MewtyColor(r8: 0xE0, g8: 0xDF, b8: 0xD5)
        let secondary = MewtyColor(r8: 0x8C, g8: 0x8A, b8: 0x80)
        let accent = MewtyColor(r8: 0x2B, g8: 0x5A, b8: 0x38)

        return MewtyTheme(
            metadata: .init(id: "paper", name: "Paper", description: "Warm archival light palette with high readability.", isDark: false),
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
            )
        )
    }()

    public nonisolated static let fallbackSolarizedLight: MewtyTheme = {
        let termBg = MewtyColor(r8: 0xFD, g8: 0xF6, b8: 0xE3)
        let termFg = MewtyColor(r8: 0x65, g8: 0x7B, b8: 0x83)
        let sidebarBg = MewtyColor(r8: 0xEE, g8: 0xE8, b8: 0xD5)
        let border = MewtyColor(r8: 0xDF, g8: 0xD8, b8: 0xC4)
        let accent = MewtyColor(r8: 0x26, g8: 0x8B, b8: 0xD2)
        let palette: [MewtyColor] = [
            MewtyColor(r8: 0x07, g8: 0x36, b8: 0x42),
            MewtyColor(r8: 0xDC, g8: 0x32, b8: 0x2F),
            MewtyColor(r8: 0x85, g8: 0x99, b8: 0x00),
            MewtyColor(r8: 0xB5, g8: 0x89, b8: 0x00),
            accent,
            MewtyColor(r8: 0xD3, g8: 0x36, b8: 0x82),
            MewtyColor(r8: 0x2A, g8: 0xA1, b8: 0x98),
            sidebarBg,
            MewtyColor(r8: 0x00, g8: 0x2B, b8: 0x36),
            MewtyColor(r8: 0xCB, g8: 0x4B, b8: 0x16),
            MewtyColor(r8: 0x58, g8: 0x6E, b8: 0x75),
            termFg,
            MewtyColor(r8: 0x83, g8: 0x94, b8: 0x96),
            MewtyColor(r8: 0x6C, g8: 0x71, b8: 0xC4),
            MewtyColor(r8: 0x93, g8: 0xA1, b8: 0xA1),
            termBg,
        ]

        return MewtyTheme(
            metadata: .init(id: "solarized-light", name: "Solarized Light", description: "Classic low-glare daylight theme.", isDark: false),
            terminal: .init(
                background: termBg,
                foreground: termFg,
                palette: palette,
                cursor: termFg,
                cursorText: termBg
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
                foreground: MewtyColor(r8: 0x58, g8: 0x6E, b8: 0x75),
                secondary: termFg,
                tertiary: MewtyColor(r8: 0x93, g8: 0xA1, b8: 0xA1),
                accent: accent,
                success: palette[2],
                warning: palette[3],
                danger: palette[1]
            ),
            tabs: .init(
                foreground: termFg,
                activeBackground: termBg,
                activeForeground: MewtyColor(r8: 0x07, g8: 0x36, b8: 0x42),
                activeBorder: border,
                hoverBackground: MewtyColor(r8: 0xE5, g8: 0xDF, b8: 0xCC),
                cornerRadius: 6,
                indicator: .none,
                indicatorColor: accent,
                indicatorSize: 3,
                activeWeight: 500
            )
        )
    }()

    public nonisolated static let embeddedFallbacks: [MewtyTheme] = [
        fallbackNord,
        fallbackOneDark,
        fallbackTokyoNight,
        fallbackCatppuccinMocha,
        fallbackPaper,
        fallbackSolarizedLight,
    ]
}

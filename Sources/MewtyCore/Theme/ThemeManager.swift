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

    /// Indicates whether the active rendered `MewtyTheme` or accessibility material state changed.
    var mewtyActiveThemeDidChange: Bool {
        (userInfo?[ThemeManager.activeThemeChangedUserInfoKey] as? Bool) ?? true
    }
}

/// Manages Mewty's two built-in dark themes (**One Dark** solid default and **Ink Mist** frosted
/// glass) and observes macOS accessibility display options (Reduce Transparency, Increase Contrast,
/// Reduce Motion) so chrome material updates live without touching user theme files on disk.
@MainActor
public final class ThemeManager {
    public static let shared = ThemeManager()

    public nonisolated static let defaultThemeName = "One Dark"
    public nonisolated static let inkMistThemeName = "Ink Mist"
    public nonisolated static let themeNotificationUserInfoKey = "theme"
    public nonisolated static let activeThemeChangedUserInfoKey = "activeThemeChanged"

    public let themes: [MewtyTheme]
    public private(set) var activeTheme: MewtyTheme

    /// Single persisted theme choice in `MewtySettings`.
    public var selectedThemeName: String { settings.values.selectedThemeName }

    /// Current resolved accessibility display options (injectable for tests).
    public var accessibilityDisplayOptions: AccessibilityDisplayOptions {
        accessibilityOptionsProvider()
    }

    private let settings: MewtySettings
    private let accessibilityOptionsProvider: () -> AccessibilityDisplayOptions
    private nonisolated(unsafe) var settingsObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var accessibilityObserver: (any NSObjectProtocol)?

    public init(
        settings: MewtySettings = .shared,
        observeAccessibility: Bool = true,
        accessibilityOptionsProvider: (() -> AccessibilityDisplayOptions)? = nil
    ) {
        self.settings = settings
        self.accessibilityOptionsProvider = accessibilityOptionsProvider ?? { .current }
        self.themes = Self.builtInThemes
        self.activeTheme = Self.resolveTheme(named: settings.values.selectedThemeName, in: Self.builtInThemes)

        self.settingsObserver = NotificationCenter.default.addObserver(
            forName: .mewtySettingsDidChange,
            object: settings,
            queue: nil
        ) { [weak self] _ in
            guard let manager = self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    manager.handleSettingsDidChange()
                }
            } else {
                Task { @MainActor [weak manager] in
                    manager?.handleSettingsDidChange()
                }
            }
        }

        if observeAccessibility {
            self.accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleAccessibilityOptionsDidChange()
                }
            }
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
    }

    /// Selects a built-in theme by name or ID (case-insensitive) and persists the single choice.
    @discardableResult
    public func selectTheme(named name: String) -> Bool {
        guard let target = findTheme(named: name) else { return false }
        settings.update { values in
            values.selectedThemeName = target.name
        }
        return true
    }

    /// Notifies observers that macOS accessibility display options changed (e.g. Reduce Transparency,
    /// Increase Contrast, or Reduce Motion).
    public func handleAccessibilityOptionsDidChange() {
        NotificationCenter.default.post(
            name: .mewtyThemeDidChange,
            object: self,
            userInfo: [
                Self.themeNotificationUserInfoKey: activeTheme,
                Self.activeThemeChangedUserInfoKey: true,
            ]
        )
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

    private nonisolated static func resolveTheme(named name: String, in themes: [MewtyTheme]) -> MewtyTheme {
        findTheme(named: name, in: themes) ?? fallbackOneDark
    }

    private func handleSettingsDidChange() {
        let next = Self.resolveTheme(named: settings.values.selectedThemeName, in: themes)
        let changed = next != activeTheme
        activeTheme = next
        guard changed else { return }
        NotificationCenter.default.post(
            name: .mewtyThemeDidChange,
            object: self,
            userInfo: [
                Self.themeNotificationUserInfoKey: next,
                Self.activeThemeChangedUserInfoKey: true,
            ]
        )
    }

    // MARK: - Built-In Dark Themes (One Dark + Ink Mist)

    /// Preserved One Dark ANSI 0..15 palette in exact order.
    public nonisolated static let oneDarkANSIPalette: [MewtyColor] = [
        MewtyColor(r8: 0x1E, g8: 0x21, b8: 0x27),
        MewtyColor(r8: 0xE0, g8: 0x6C, b8: 0x75),
        MewtyColor(r8: 0x98, g8: 0xC3, b8: 0x79),
        MewtyColor(r8: 0xD1, g8: 0x9A, b8: 0x66),
        MewtyColor(r8: 0x61, g8: 0xAF, b8: 0xEF),
        MewtyColor(r8: 0xC6, g8: 0x78, b8: 0xDD),
        MewtyColor(r8: 0x56, g8: 0xB6, b8: 0xC2),
        MewtyColor(r8: 0xAB, g8: 0xB2, b8: 0xBF),
        MewtyColor(r8: 0x5C, g8: 0x63, b8: 0x70),
        MewtyColor(r8: 0xE0, g8: 0x6C, b8: 0x75),
        MewtyColor(r8: 0x98, g8: 0xC3, b8: 0x79),
        MewtyColor(r8: 0xD1, g8: 0x9A, b8: 0x66),
        MewtyColor(r8: 0x61, g8: 0xAF, b8: 0xEF),
        MewtyColor(r8: 0xC6, g8: 0x78, b8: 0xDD),
        MewtyColor(r8: 0x56, g8: 0xB6, b8: 0xC2),
        MewtyColor(r8: 0xFF, g8: 0xFF, b8: 0xFF),
    ]

    /// One Dark — solid default and fallback dark theme (colors & ANSI order preserved verbatim).
    public nonisolated static let fallbackOneDark: MewtyTheme = {
        let background = MewtyColor(r8: 0x28, g8: 0x2C, b8: 0x34)
        let foreground = MewtyColor(r8: 0xAB, g8: 0xB2, b8: 0xBF)
        let palette = oneDarkANSIPalette
        let panelBg = background.blended(withFraction: 0.14, of: .black)
        let panelSurface = panelBg.blended(withFraction: 0.07, of: .white)
        let panelBorder = MewtyColor.white.withAlpha(0.09)
        let secondary = foreground.blended(withFraction: 0.36, of: background)
        let tertiary = foreground.blended(withFraction: 0.58, of: background)
        let accent = palette[4]

        return MewtyTheme(
            metadata: .init(
                id: "one-dark",
                name: defaultThemeName,
                description: "Balanced slate dark palette with crisp solid surfaces.",
                isDark: true
            ),
            material: .solid,
            terminal: .init(
                background: background,
                foreground: foreground,
                palette: palette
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
                neutralDot: tertiary.withAlpha(0.48),
                accent: accent,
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
                indicatorColor: accent,
                indicatorSize: 3,
                activeWeight: 500
            )
        )
    }()

    /// Ink Mist (墨雾) — original dark theme sampled from `Resources/Mewty.svg` with solid
    /// ink-paper terminal and exclusive native behind-window frosted glass on auxiliary chrome.
    public nonisolated static let inkMist: MewtyTheme = {
        let terminalBg = MewtyColor(r8: 0x24, g8: 0x27, b8: 0x2B)
        let primaryFg = MewtyColor(r8: 0xF6, g8: 0xF1, b8: 0xE9)
        let secondaryFg = MewtyColor(r8: 0xC1, g8: 0xC9, b8: 0xCF)
        let mutedFg = MewtyColor(r8: 0xA3, g8: 0xAF, b8: 0xBA)
        let neutralDot = MewtyColor(r8: 0x89, g8: 0x97, b8: 0xA4)

        let accent = MewtyColor(r8: 0xA6, g8: 0xD2, b8: 0xDE)
        let selectionBg = MewtyColor(r8: 0x40, g8: 0x56, b8: 0x66)

        let sidebarSolidFallback = MewtyColor(r8: 0x20, g8: 0x25, b8: 0x2A)
        let panelSurface = MewtyColor(r8: 0x2B, g8: 0x2F, b8: 0x33)
        let separator = MewtyColor(r8: 0x41, g8: 0x4A, b8: 0x51)

        let selectedBg = MewtyColor(r8: 0x36, g8: 0x43, b8: 0x4D)
        let hoverBg = MewtyColor(r8: 0x2C, g8: 0x36, b8: 0x3E)

        let danger = MewtyColor(r8: 0xF1, g8: 0x9A, b8: 0x92)
        let warning = MewtyColor(r8: 0xEA, g8: 0xC4, b8: 0x83)
        let success = MewtyColor(r8: 0x9C, g8: 0xD3, b8: 0xAE)
        let glassTint = MewtyColor(r8: 0x1B, g8: 0x20, b8: 0x25)

        let ansiPalette: [MewtyColor] = [
            // 0..7
            MewtyColor(r8: 0x17, g8: 0x1A, b8: 0x1E),
            MewtyColor(r8: 0xF1, g8: 0x9A, b8: 0x92),
            MewtyColor(r8: 0x9C, g8: 0xD3, b8: 0xAE),
            MewtyColor(r8: 0xEA, g8: 0xC4, b8: 0x83),
            MewtyColor(r8: 0x94, g8: 0xBA, b8: 0xE9),
            MewtyColor(r8: 0xCA, g8: 0xAF, b8: 0xE3),
            MewtyColor(r8: 0x8C, g8: 0xCF, b8: 0xD1),
            MewtyColor(r8: 0xE0, g8: 0xDF, b8: 0xDA),
            // 8..15
            MewtyColor(r8: 0x86, g8: 0x93, b8: 0x9E),
            MewtyColor(r8: 0xFF, g8: 0xB2, b8: 0xA9),
            MewtyColor(r8: 0xB3, g8: 0xE6, b8: 0xC0),
            MewtyColor(r8: 0xFF, g8: 0xDA, b8: 0x9A),
            MewtyColor(r8: 0xB3, g8: 0xD2, b8: 0xFA),
            MewtyColor(r8: 0xE1, g8: 0xC7, b8: 0xF7),
            MewtyColor(r8: 0xA6, g8: 0xE5, b8: 0xE4),
            MewtyColor(r8: 0xFC, g8: 0xF9, b8: 0xF2),
        ]

        return MewtyTheme(
            metadata: .init(
                id: "ink-mist",
                name: inkMistThemeName,
                description: "Quiet ink-paper dark surface with translucent frosted chrome.",
                isDark: true
            ),
            material: .frostedGlass(
                tint: glassTint,
                sidebarOpacity: 0.86,
                popoverOpacity: 0.90
            ),
            terminal: .init(
                background: terminalBg,
                foreground: primaryFg,
                palette: ansiPalette,
                cursor: accent,
                cursorText: terminalBg,
                selectionBackground: selectionBg,
                selectionForeground: primaryFg
            ),
            chrome: .init(
                windowBackground: terminalBg,
                sidebarBackground: sidebarSolidFallback,
                detailsBackground: sidebarSolidFallback,
                sidebarDivider: separator,
                detailsDivider: separator,
                panelBackground: sidebarSolidFallback,
                panelSurface: panelSurface,
                panelBorder: separator
            ),
            semantic: .init(
                foreground: primaryFg,
                secondary: secondaryFg,
                tertiary: mutedFg,
                neutralDot: neutralDot,
                accent: accent,
                success: success,
                warning: warning,
                danger: danger
            ),
            tabs: .init(
                foreground: secondaryFg,
                activeBackground: selectedBg,
                activeForeground: primaryFg,
                activeBorder: nil,
                hoverBackground: hoverBg,
                cornerRadius: 6,
                indicator: .none,
                indicatorColor: accent,
                indicatorSize: 3,
                activeWeight: 600
            )
        )
    }()

    /// The complete set of built-in Mewty themes. Adding a new original theme only requires
    /// appending its `MewtyTheme` definition with an explicit `material` declaration here.
    public nonisolated static let builtInThemes: [MewtyTheme] = [
        fallbackOneDark,
        inkMist,
    ]

    public nonisolated static var embeddedFallbacks: [MewtyTheme] {
        builtInThemes
    }
}

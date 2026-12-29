import Foundation
import Testing
@testable import MewtyCore

@Suite("Solid Themes & ThemeManager")
struct ThemeTests {
    @Test("Parses hex RGB, hex RGBA, rgb/rgba CSS functions, transparent/none, and WCAG contrasting label color")
    func parsesColorFormatsAndContrast() throws {
        let hex6 = MewtyColor(parsing: "#2E3440")
        #expect(hex6?.hexRGB == "#2e3440")
        #expect(hex6?.alpha == 1.0)

        let hex8 = MewtyColor(parsing: "#2C2C2CCC")
        #expect(hex8?.hexRGB == "#2c2c2c")
        #expect(abs((hex8?.alpha ?? 0) - 0.8) < 0.01)

        let hex3 = MewtyColor(parsing: "#f0a")
        #expect(hex3?.hexRGB == "#ff00aa")

        let rgba = MewtyColor(parsing: "rgba(255, 255, 255, 0.16)")
        #expect(rgba?.hexRGB == "#ffffff")
        #expect(abs((rgba?.alpha ?? 0) - 0.16) < 0.001)

        #expect(MewtyColor(parsing: "transparent")?.alpha == 0.0)
        #expect(MewtyColor(parsing: "none") == nil)
        #expect(MewtyColor(parsing: "auto") == nil)

        // Bright accent -> dark label; deep dark accent -> white label.
        let brightCyan = try #require(MewtyColor(parsing: "#88C0D0"))
        #expect(brightCyan.contrastingLabelColor.relativeLuminance < 0.1)
        let deepIndigo = try #require(MewtyColor(parsing: "#1E293B"))
        #expect(deepIndigo.contrastingLabelColor.hexRGB == "#ffffff")
    }

    @Test("Parses solid .mewtytheme files, flattens translucent surfaces onto opaque backing, and renders solid Ghostty config")
    func parsesSolidMewtyThemes() throws {
        let lightPaperTOML = """
        [meta]
        name = "Paper Custom"
        mode = "light"
        description = "Warm solid editorial light"

        [terminal]
        foreground = "#24292E"
        background = "#FFFFFF"
        cursor = "#18181B"
        selection-background = "#E4E4E7"
        palette = [
            "#24292E", "#D73A49", "#28A745", "#DBAB09",
            "#0366D6", "#5A32A3", "#0598BC", "#45494E",
            "#959DA5", "#CB2431", "#22863A", "#B08800",
            "#005CC5", "#5A32A3", "#3192AA", "#191C20",
        ]

        [sidebar]
        border-right = "none"
        background = "rgba(240, 240, 240, 0.5)"

        [tab]
        indicator = "bar"
        indicator-color = "#0366D6"
        indicator-size = 3

        [tab.active]
        background = "rgba(255,255,255,0.9)"
        foreground = "#18181B"
        border = "1px solid #e5e5e5"
        font-weight = 700
        """

        let theme = try #require(ThemeParser.parse(lightPaperTOML, fallbackID: "paper-custom"))
        #expect(theme.name == "Paper Custom")
        #expect(theme.isDark == false)
        #expect(theme.sidebarDividerColor == nil)
        #expect(theme.sidebarBackground.alpha == 1.0)
        #expect(theme.tabIndicator == .bar)
        #expect(theme.tabIndicatorColor.hexRGB == "#0366d6")
        #expect(theme.tabActiveBorder?.hexRGB == "#e5e5e5")
        #expect(theme.tabActiveWeight == 700)

        let renderedGhostty = theme.makeGhosttyConfiguration().rendered
        #expect(renderedGhostty.contains("background-opacity = 1"))
        #expect(renderedGhostty.contains("background = #ffffff"))
        #expect(renderedGhostty.contains("foreground = #24292e"))
        #expect(renderedGhostty.contains("palette = 0=#24292e"))
        #expect(renderedGhostty.contains("palette = 15=#191c20"))
    }

    @Test("All 6 embedded solid themes load cleanly and GhosttyRuntime hot-applies every theme with zero diagnostics")
    @MainActor
    func embeddedSolidThemesAndGhosttyValidation() throws {
        let embedded = ThemeManager.embeddedFallbacks
        let names = Set(embedded.map(\.name))
        #expect(names == Set([
            "Nord",
            "One Dark",
            "Tokyo Night",
            "Catppuccin Mocha",
            "Paper",
            "Solarized Light",
        ]))

        let runtime = GhosttyRuntime.shared
        let originalTheme = runtime.currentTheme
        defer { runtime.applyTheme(originalTheme) }

        for theme in embedded {
            #expect(theme.terminalPalette.count == 16)
            #expect(theme.terminalBackground.alpha == 1.0)
            #expect(theme.windowBackground.alpha == 1.0)
            let ghosttyRendered = theme.makeGhosttyConfiguration().rendered
            #expect(ghosttyRendered.contains("background-opacity = 1"))
            #expect(ghosttyRendered.contains("palette = 0=#"))
            #expect(ghosttyRendered.contains("palette = 15=#"))

            runtime.applyTheme(theme)
            #expect(
                runtime.controller.lastConfigurationIssue == nil,
                "Ghostty rejected theme \(theme.name): \(runtime.controller.lastConfigurationIssue ?? "")"
            )
        }
    }

    @Test("ThemeManager loads user .mewtytheme files only, switches Auto Light/Dark slots, and persists across reload")
    @MainActor
    func themeManagerLoadsOnlyMewtyThemesAndPersistsSlots() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-theme-test-\(UUID().uuidString)", isDirectory: true)
        let themesDir = tempDir.appendingPathComponent("themes", isDirectory: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // `.mewtytheme` is loaded; legacy `.ottytheme` is intentionally ignored.
        try """
        [meta]
        name = "Studio Dark"
        mode = "dark"
        [terminal]
        foreground = "#E6EDF3"
        background = "#0D1117"
        """.write(to: themesDir.appendingPathComponent("studio-dark.mewtytheme"), atomically: true, encoding: .utf8)

        try """
        [meta]
        name = "Ignored Legacy"
        mode = "dark"
        [terminal]
        foreground = "#FFFFFF"
        background = "#000000"
        """.write(to: themesDir.appendingPathComponent("legacy.ottytheme"), atomically: true, encoding: .utf8)

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let isolatedSettings = MewtySettings(configFileURL: settingsURL)

        var isSystemDark = true
        let manager = ThemeManager(
            themeDirectories: [themesDir],
            settings: isolatedSettings,
            observeSystemAppearance: false,
            systemIsDarkProvider: { isSystemDark }
        )

        #expect(manager.themes.contains { $0.name == "Studio Dark" })
        #expect(!manager.themes.contains { $0.name == "Ignored Legacy" })
        #expect(manager.followSystemAppearance == true)
        #expect(manager.activeTheme.name == "Nord")

        // Flip system to Light -> auto-switches to Paper.
        isSystemDark = false
        manager.syncWithSystemAppearance()
        #expect(manager.activeTheme.name == "Paper")

        // Selecting a dark theme directly activates immediately and disables Auto follow.
        #expect(manager.selectTheme(named: "Studio Dark", respectAutoSlots: false) == true)
        #expect(manager.followSystemAppearance == false)
        #expect(manager.activeTheme.name == "Studio Dark")

        // Reload with same persisted settings preserves user's saved selection.
        let reloadedSettings = MewtySettings(configFileURL: settingsURL)
        let restored = ThemeManager(
            themeDirectories: [themesDir],
            settings: reloadedSettings,
            observeSystemAppearance: false,
            systemIsDarkProvider: { false }
        )
        #expect(restored.followSystemAppearance == false)
        #expect(restored.activeTheme.name == "Studio Dark")
    }

    @Test("A palette color that cannot be read falls back on its own without moving the others")
    func unreadablePaletteColor() throws {
        func palette(_ second: String) throws -> [String] {
            let theme = try #require(ThemeParser.parse("""
            [terminal]
            background = "#101010"
            palette = ["#000001", "\(second)", "#000003"]
            """))
            return theme.terminal.palette.map(\.hexRGB)
        }
        let valid = try palette("#000002")
        let invalid = try palette("#zz0000")
        #expect(valid.count == 16)
        #expect(valid.prefix(3) == ["#000001", "#000002", "#000003"])
        #expect(invalid[1] == ThemeDefaults.darkANSIPalette[1].hexRGB)
        #expect(invalid.enumerated().filter { $0.offset != 1 }.map(\.element)
            == valid.enumerated().filter { $0.offset != 1 }.map(\.element))
    }
}

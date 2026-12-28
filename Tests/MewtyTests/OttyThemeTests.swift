import Foundation
import Testing
@testable import MewtyCore

@Suite("Otty Themes")
struct OttyThemeTests {
    @Test("Parses hex RGB, hex RGBA, rgb/rgba CSS functions, and transparent/none")
    func parsesColorFormats() {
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
    }

    @Test("Parses rich Otty themes including macOS vibrancy, indicators, and Floating Card container")
    func parsesRichOttyThemeFeatures() throws {
        let floatingCardTOML = """
        [meta]
        name = "Floating Card"
        mode = "light"
        description = "Frosted glass + card"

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

        [window]
        material = "glass"

        [sidebar]
        border-right = "none"
        background = "#ffffff00"
        material = "glass"

        [tab.active]
        background = "rgba(255,255,255,0.9)"
        foreground = "#18181B"
        border = "1px solid #e5e5e5"
        font-weight = 700

        [container]
        background = "#FFFFFF"
        radius = 15
        shadow = "0 1.5px 6px rgba(0,0,0,0.18)"
        margin = [4, 16, 16, 16]
        border = "1px solid #e5e5e5"
        """

        let cardTheme = try #require(ThemeParser.parse(floatingCardTOML, fallbackID: "floating-card"))
        #expect(cardTheme.name == "Floating Card")
        #expect(cardTheme.isDark == false)
        #expect(cardTheme.windowMaterial == .glass)
        #expect(cardTheme.sidebarDividerColor == nil)
        #expect(cardTheme.usesAnyTranslucency == true)
        #expect(cardTheme.container.isCard == true)
        #expect(cardTheme.container.cornerRadius == 15)
        #expect(cardTheme.container.margin == MewtyEdgeInsets(top: 4, right: 16, bottom: 16, left: 16))
        #expect(cardTheme.container.borderColor?.hexRGB == "#e5e5e5")
        #expect(cardTheme.container.hasShadow == true)
        #expect(cardTheme.tabActiveBorder?.hexRGB == "#e5e5e5")
        #expect(cardTheme.tabActiveWeight == 700)

        let glassDarkTOML = """
        [meta]
        name = "Glass Dark"
        mode = "dark"
        [terminal]
        foreground = "#F7F8FF"
        background = "none"
        palette = ["#252A35", "#FF8A8A", "#A8D46F", "#E8C778", "#8DB7FF", "#D1A3FF", "#7FD6C2", "#E3E6F0", "#747B8E", "#FFB0A8", "#C8EA90", "#F2DA9A", "#B2CCFF", "#E0C2FF", "#A3E6D8", "#FFFFFF"]
        [window]
        material = "vibrancy-regular"
        [sidebar]
        background = "#2528325d"
        border-right = "none"
        [tab]
        indicator = "bar"
        indicator-color = "#60CDFF"
        indicator-size = 3
        """

        let glass = try #require(ThemeParser.parse(glassDarkTOML, fallbackID: "glass-dark"))
        #expect(glass.isDark == true)
        #expect(glass.terminalBackgroundIsTransparent == true)
        #expect(glass.windowMaterial == .vibrancyRegular)
        #expect(glass.tabIndicator == .bar)
        #expect(glass.tabIndicatorColor.hexRGB == "#60cdff")
        let renderedGhostty = glass.makeGhosttyConfiguration().rendered
        #expect(renderedGhostty.contains("background-opacity = 0"))
        #expect(renderedGhostty.contains("foreground = #f7f8ff"))
        #expect(renderedGhostty.contains("palette = 15=#ffffff"))
    }

    @Test("Parses config.toml theme and theme-dark slots accurately")
    func parsesOttyConfigPreferences() {
        let sample = """
        foreground = "#abb2bf"
        background = "#282c34"
        theme-dark = "One Dark"
        theme = "Paper" # light theme comment
        """
        let prefs = OttyThemeMigrator.parseConfigPreferences(sample)
        #expect(prefs.lightThemeName == "Paper")
        #expect(prefs.darkThemeName == "One Dark")
    }

    @Test("Parses every local ~/.config/otty/themes/*.ottytheme file cleanly when installed")
    func parsesAllLocalOttyThemes() throws {
        let localDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/otty/themes", isDirectory: true)
        guard FileManager.default.fileExists(atPath: localDir.path) else {
            return
        }

        let themeFiles = try FileManager.default.contentsOfDirectory(
            at: localDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension.lowercased() == "ottytheme" }

        let loaded = ThemeManager.loadThemes(from: [localDir])
        #expect(loaded.count >= themeFiles.count)
        #expect(loaded.count >= 20)

        for theme in loaded {
            #expect(!theme.name.isEmpty)
            #expect(theme.terminalPalette.count == 16)
            let ghosttyRendered = theme.makeGhosttyConfiguration().rendered
            #expect(ghosttyRendered.contains("background = #"))
            #expect(ghosttyRendered.contains("foreground = #"))
            #expect(ghosttyRendered.contains("palette = 0=#"))
            #expect(ghosttyRendered.contains("palette = 15=#"))
        }

        // Spot check iconic Otty themes
        let paper = try #require(loaded.first { $0.name == "Paper" })
        #expect(paper.isDark == false)
        #expect(paper.terminalBackground.hexRGB == "#fcfbf9")
        #expect(paper.sidebarBackground.hexRGB == "#f5f4f0")

        let nord = try #require(loaded.first { $0.name == "Nord" })
        #expect(nord.isDark == true)
        #expect(nord.terminalBackground.hexRGB == "#2e3440")
        #expect(nord.accent.hexRGB == "#88c0d0")

        let acrylic = try #require(loaded.first { $0.name == "Acrylic Dark" })
        #expect(acrylic.windowMaterial == .none)
        #expect(acrylic.sidebarMaterial == .glass)
        #expect(acrylic.tabIndicator == .bar)
    }

    @Test("GhosttyRuntime hot-applies every local Otty theme with zero Ghostty config diagnostics")
    @MainActor
    func ghosttyAcceptsAllLocalOttyThemes() {
        let runtime = GhosttyRuntime.shared
        let originalTheme = runtime.currentTheme
        defer { runtime.applyTheme(originalTheme) }

        let themes = ThemeManager.shared.themes
        #expect(!themes.isEmpty)

        for theme in themes {
            runtime.applyTheme(theme)
            #expect(
                runtime.controller.lastConfigurationIssue == nil,
                "Ghostty rejected theme \(theme.name): \(runtime.controller.lastConfigurationIssue ?? "")"
            )
        }
    }

    @Test("ThemeManager inherits Otty config.toml defaults, switches themes, and tracks Auto Light/Dark")
    @MainActor
    func themeManagerBootstrapsAndSwitches() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-theme-test-\(UUID().uuidString)", isDirectory: true)
        let themesDir = tempDir.appendingPathComponent("themes", isDirectory: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("config.toml")
        try """
        theme = "Paper"
        theme-dark = "Nord"
        """.write(to: configURL, atomically: true, encoding: .utf8)

        let suiteName = "dev.mewty.theme.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let isolatedSettings = MewtySettings(configFileURL: settingsURL)

        var isSystemDark = true
        let manager = ThemeManager(
            themeDirectories: [themesDir], // empty -> exercises embedded Paper/Nord/One Dark fallback
            settings: isolatedSettings,
            userDefaults: defaults,
            ottyConfigURL: configURL,
            observeSystemAppearance: false,
            systemIsDarkProvider: { isSystemDark }
        )

        #expect(manager.followSystemAppearance == true)
        #expect(manager.activeTheme.name == "Nord")

        // Flip system to Light -> auto-switches to Paper
        isSystemDark = false
        manager.syncWithSystemAppearance()
        #expect(manager.activeTheme.name == "Paper")

        // Selecting a dark theme directly from menu activates immediately
        #expect(manager.selectTheme(named: "One Dark", respectAutoSlots: false) == true)
        #expect(manager.followSystemAppearance == false)
        #expect(manager.activeTheme.name == "One Dark")

        // Reload with same persisted settings preserves user's saved selection
        let reloadedSettings = MewtySettings(configFileURL: settingsURL)
        let restored = ThemeManager(
            themeDirectories: [themesDir],
            settings: reloadedSettings,
            userDefaults: defaults,
            ottyConfigURL: configURL,
            observeSystemAppearance: false,
            systemIsDarkProvider: { false }
        )
        #expect(restored.followSystemAppearance == false)
        #expect(restored.activeTheme.name == "One Dark")
    }
}

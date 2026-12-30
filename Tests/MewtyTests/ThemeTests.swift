import AppKit
import Foundation
import Testing
@testable import MewtyCore

@Suite("Two Dark Themes, Ink Mist Glass & Material System")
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

        let brightCyan = try #require(MewtyColor(parsing: "#88C0D0"))
        #expect(brightCyan.contrastingLabelColor.relativeLuminance < 0.1)
        let deepIndigo = try #require(MewtyColor(parsing: "#1E293B"))
        #expect(deepIndigo.contrastingLabelColor.hexRGB == "#ffffff")
    }

    @Test("Exactly two dark themes exist: One Dark (solid default) and Ink Mist (exact palette, ANSI 0..15, and >= 4.5:1 contrast)")
    @MainActor
    func twoDarkThemesExactPaletteContrastAndGhosttyValidation() throws {
        let themes = ThemeManager.builtInThemes
        #expect(themes.count == 2)
        #expect(themes.map(\.id) == ["one-dark", "ink-mist"])
        #expect(themes.map(\.name) == ["One Dark", "Ink Mist"])
        #expect(themes.allSatisfy { $0.isDark })

        // 1. One Dark preserves existing solid colors & ANSI 0..15 order.
        let oneDark = ThemeManager.fallbackOneDark
        #expect(oneDark.material == .solid)
        #expect(oneDark.terminalBackground.hexRGB == "#282c34")
        #expect(oneDark.terminalForeground.hexRGB == "#abb2bf")
        #expect(oneDark.terminalPalette.map(\.hexRGB) == [
            "#1e2127", "#e06c75", "#98c379", "#d19a66",
            "#61afef", "#c678dd", "#56b6c2", "#abb2bf",
            "#5c6370", "#e06c75", "#98c379", "#d19a66",
            "#61afef", "#c678dd", "#56b6c2", "#ffffff",
        ])

        // 2. Ink Mist matches EVERY sRGB value and ANSI 0..15 entry verbatim.
        let ink = ThemeManager.inkMist
        #expect(ink.id == "ink-mist")
        #expect(ink.name == "Ink Mist")
        #expect(ink.terminalBackground.hexRGB == "#24272b")
        #expect(ink.terminalForeground.hexRGB == "#f6f1e9")
        #expect(ink.secondary.hexRGB == "#c1c9cf")
        #expect(ink.tertiary.hexRGB == "#a3afba")
        #expect(ink.neutralDot.hexRGB == "#8997a4")
        #expect(ink.accent.hexRGB == "#a6d2de")
        #expect(ink.cursorColor?.hexRGB == "#a6d2de")
        #expect(ink.cursorTextColor?.hexRGB == "#24272b")
        #expect(ink.selectionBackground?.hexRGB == "#405666")
        #expect(ink.selectionForeground?.hexRGB == "#f6f1e9")
        #expect(ink.sidebarBackground.hexRGB == "#20252a")
        #expect(ink.detailsBackground.hexRGB == "#20252a")
        #expect(ink.panelSurface.hexRGB == "#2b2f33")
        #expect(ink.sidebarDividerColor?.hexRGB == "#414a51")
        #expect(ink.detailsDividerColor?.hexRGB == "#414a51")
        #expect(ink.tabActiveBackground.hexRGB == "#36434d")
        #expect(ink.tabHoverBackground.hexRGB == "#2c363e")
        #expect(ink.tabCornerRadius == 6)
        #expect(ink.tabIndicator == .none)
        #expect(ink.tabActiveWeight >= 600)
        #expect(ink.danger.hexRGB == "#f19a92")
        #expect(ink.warning.hexRGB == "#eac483")
        #expect(ink.success.hexRGB == "#9cd3ae")
        #expect(ink.terminalPalette.map(\.hexRGB) == [
            "#171a1e", "#f19a92", "#9cd3ae", "#eac483",
            "#94bae9", "#caafe3", "#8ccfd1", "#e0dfda",
            "#86939e", "#ffb2a9", "#b3e6c0", "#ffda9a",
            "#b3d2fa", "#e1c7f7", "#a6e5e4", "#fcf9f2",
        ])

        guard case let .frostedGlass(tint, sidebarOpacity, popoverOpacity) = ink.material else {
            Issue.record("Ink Mist must declare frostedGlass material")
            return
        }
        #expect(tint.hexRGB == "#1b2025")
        #expect(abs(sidebarOpacity - 0.86) < 0.001)
        #expect(abs(popoverOpacity - 0.90) < 0.001)

        // 3. WCAG contrast >= 4.5:1 on solid surfaces AND composited frosted tint over white & black desktops.
        let termContrast = ink.terminalForeground.contrastRatio(with: ink.terminalBackground)
        #expect(termContrast > 13.0 && termContrast < 13.8)
        #expect(ink.foreground.contrastRatio(with: ink.sidebarBackground) >= 4.5)
        #expect(ink.secondary.contrastRatio(with: ink.sidebarBackground) >= 4.5)
        #expect(ink.tertiary.contrastRatio(with: ink.sidebarBackground) >= 4.5)
        #expect(ink.foreground.contrastRatio(with: ink.tabActiveBackground) >= 4.5)

        let glassOverWhite = tint.withAlpha(sidebarOpacity).composited(over: .white)
        let glassOverBlack = tint.withAlpha(sidebarOpacity).composited(over: .black)
        for backdrop in [glassOverWhite, glassOverBlack] {
            #expect(ink.foreground.contrastRatio(with: backdrop) >= 4.5)
            #expect(ink.secondary.contrastRatio(with: backdrop) >= 4.5)
            #expect(ink.tertiary.contrastRatio(with: backdrop) >= 4.5)
        }

        // 4. Both themes produce `background-opacity = 1`, 16 ANSI colors, and 0 libghostty diagnostics!
        let runtime = GhosttyRuntime.shared
        let originalTheme = runtime.currentTheme
        defer { runtime.applyTheme(originalTheme) }

        for theme in themes {
            #expect(theme.terminalPalette.count == 16)
            #expect(theme.terminalBackground.alpha == 1.0)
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

    @Test("Single theme preference migrates legacy One Dark, falls back removed themes to One Dark without rewriting disk, and leaves old user themes untouched")
    @MainActor
    func singleThemeSelectionLegacyMigrationAndDiskPreservation() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // User's old `~/.config/mewty/themes/` directory must never be modified or deleted.
        let legacyThemesDir = tempDir.appendingPathComponent("themes", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyThemesDir, withIntermediateDirectories: true)
        let customThemeFile = legacyThemesDir.appendingPathComponent("studio.mewtytheme")
        let customThemeBytes = Data("[meta]\nname = \"Studio\"\n".utf8)
        try customThemeBytes.write(to: customThemeFile)

        // 1. Default fresh install -> One Dark.
        let freshURL = tempDir.appendingPathComponent("fresh.json")
        let freshSettings = MewtySettings(configFileURL: freshURL)
        let freshManager = ThemeManager(settings: freshSettings, observeAccessibility: false)
        #expect(freshManager.activeTheme == ThemeManager.fallbackOneDark)

        // 2. Legacy Auto Light/Dark with darkThemeName = "One Dark" migrates cleanly to One Dark without rewriting file.
        let legacyOneDarkURL = tempDir.appendingPathComponent("legacy-onedark.json")
        let legacyOneDarkRaw = Data(#"{"settingsSchemaVersion":2,"themeFollowsSystem":true,"lightThemeName":"Paper","darkThemeName":"One Dark","selectedThemeName":"Paper"}"#.utf8)
        try legacyOneDarkRaw.write(to: legacyOneDarkURL)
        let legacyOneDarkSettings = MewtySettings(configFileURL: legacyOneDarkURL)
        let legacyOneDarkManager = ThemeManager(settings: legacyOneDarkSettings, observeAccessibility: false)
        #expect(legacyOneDarkManager.activeTheme == ThemeManager.fallbackOneDark)
        #expect(try Data(contentsOf: legacyOneDarkURL) == legacyOneDarkRaw)

        // 3. Removed/unknown theme ("Nord" / "Paper") falls back to One Dark at runtime without silently overwriting disk!
        let removedURL = tempDir.appendingPathComponent("removed.json")
        let removedRaw = Data(#"{"settingsSchemaVersion":2,"themeFollowsSystem":false,"selectedThemeName":"Nord"}"#.utf8)
        try removedRaw.write(to: removedURL)
        let removedSettings = MewtySettings(configFileURL: removedURL)
        let removedManager = ThemeManager(settings: removedSettings, observeAccessibility: false)
        #expect(removedManager.activeTheme == ThemeManager.fallbackOneDark)
        #expect(try Data(contentsOf: removedURL) == removedRaw)

        // 4. Selecting Ink Mist persists and survives reload, and unknown names are rejected cleanly.
        #expect(freshManager.selectTheme(named: "ink-mist") == true)
        #expect(freshManager.activeTheme == ThemeManager.inkMist)
        #expect(freshManager.selectTheme(named: "Nord") == false)
        #expect(freshManager.activeTheme == ThemeManager.inkMist)

        let reloadedSettings = MewtySettings(configFileURL: freshURL)
        let reloadedManager = ThemeManager(settings: reloadedSettings, observeAccessibility: false)
        #expect(reloadedManager.activeTheme == ThemeManager.inkMist)

        // 5. External theme edited on disk applies on reloadFromDisk.
        try #"{"settingsSchemaVersion":3,"selectedThemeName":"One Dark"}"#
            .write(to: freshURL, atomically: true, encoding: .utf8)
        reloadedSettings.reloadFromDisk()
        #expect(reloadedManager.activeTheme == ThemeManager.fallbackOneDark)

        // Legacy themes directory untouched byte-for-byte!
        #expect(try Data(contentsOf: customThemeFile) == customThemeBytes)
    }

    @Test("Material is strictly theme-driven across One Dark <-> Ink Mist hot-switch, accessibility Reduce Transparency / Increase Contrast / Reduce Motion, and all 4 regions")
    @MainActor
    func materialResolutionAccessibilityAndHotSwitchAcrossAllRegions() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        var accessibility = AccessibilityDisplayOptions.standard
        let themes = ThemeManager(
            settings: settings,
            observeAccessibility: false,
            accessibilityOptionsProvider: { accessibility }
        )

        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        defer { store.terminateAll() }
        let main = MainWindowController(tabStore: store, themeManager: themes, settings: settings)
        let mainWindow = try #require(main.window)
        defer { main.close() }
        main.toggleDetailsPanel(nil) // make Details visible too!

        let settingsController = SettingsWindowController(settings: settings, themeManager: themes)
        let settingsWindow = try #require(settingsController.window)
        defer { settingsController.close() }
        settingsController.selectSection(.appearance)

        // Open Command Palette too!
        main.toggleCommandPalette(nil)
        let palette = try #require(main.quickSwitcher)

        // 1. One Dark: 100% solid everywhere, ZERO NSVisualEffectView anywhere!
        #expect(themes.activeTheme == ThemeManager.fallbackOneDark)
        #expect(mainWindow.isOpaque == true)
        #expect(settingsWindow.isOpaque == true)
        #expect(main.railView.materialBackdrop.activeVisualEffectView == nil)
        #expect(main.detailsPanelView.materialBackdrop.activeVisualEffectView == nil)
        #expect(settingsController.sidebarBackdrop.activeVisualEffectView == nil)
        #expect(palette.materialBackdrop.activeVisualEffectView == nil)
        #expect(views(of: NSVisualEffectView.self, in: main.stageView).isEmpty)

        // 2. Hot-switch One Dark -> Ink Mist: single NSVisualEffectView in ONLY the 4 regions!
        #expect(themes.selectTheme(named: "Ink Mist") == true)
        // Simulate Settings being restored from Dock after theme switched while not key.
        settingsController.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: settingsWindow))

        #expect(mainWindow.isOpaque == false)
        #expect(mainWindow.backgroundColor == .clear)
        #expect(settingsWindow.isOpaque == false)
        #expect(main.railView.materialBackdrop.activeVisualEffectView?.material == .sidebar)
        #expect(main.detailsPanelView.materialBackdrop.activeVisualEffectView?.material == .sidebar)
        #expect(settingsController.sidebarBackdrop.activeVisualEffectView?.material == .sidebar)
        #expect(palette.materialBackdrop.activeVisualEffectView?.material == .popover)
        // Exactly ONE NSVisualEffectView per continuous region, ZERO in center terminal stage!
        #expect(views(of: NSVisualEffectView.self, in: main.railView).count == 1)
        #expect(views(of: NSVisualEffectView.self, in: main.detailsPanelView).count == 1)
        #expect(views(of: NSVisualEffectView.self, in: main.stageView).isEmpty)
        #expect(main.stageView.headerView.layer?.backgroundColor == ThemeManager.inkMist.terminalBackground.cgColor)

        // 3. Reduce Transparency -> Ink Mist immediately falls back to solid #20252A with ZERO effect views!
        accessibility = AccessibilityDisplayOptions(reduceTransparency: true, increaseContrast: false, reduceMotion: false)
        themes.handleAccessibilityOptionsDidChange()
        settingsController.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: settingsWindow))

        #expect(mainWindow.isOpaque == true)
        #expect(settingsWindow.isOpaque == true)
        #expect(main.railView.materialBackdrop.activeVisualEffectView == nil)
        #expect(main.detailsPanelView.materialBackdrop.activeVisualEffectView == nil)
        #expect(settingsController.sidebarBackdrop.activeVisualEffectView == nil)
        #expect(palette.materialBackdrop.activeVisualEffectView == nil)
        #expect(
            ThemeManager.inkMist.resolvedSurfaceMaterial(for: .sidebar, accessibility: accessibility)
                == .solid(background: ThemeManager.inkMist.sidebarBackground)
        )

        // Increase Contrast also enforces solid fallback.
        accessibility = AccessibilityDisplayOptions(reduceTransparency: false, increaseContrast: true, reduceMotion: false)
        #expect(
            ThemeManager.inkMist.resolvedSurfaceMaterial(for: .commandPalette, accessibility: accessibility)
                == .solid(background: ThemeManager.inkMist.panelBackground)
        )

        // Restore normal accessibility -> frosted glass returns cleanly without duplicate layers!
        accessibility = .standard
        themes.handleAccessibilityOptionsDidChange()
        #expect(views(of: NSVisualEffectView.self, in: main.railView).count == 1)
        #expect(views(of: NSVisualEffectView.self, in: main.detailsPanelView).count == 1)

        // 4. Hot-switch Ink Mist -> One Dark -> zero residual transparency or effect views!
        #expect(themes.selectTheme(named: "One Dark") == true)
        settingsController.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: settingsWindow))
        #expect(mainWindow.isOpaque == true)
        #expect(mainWindow.backgroundColor == ThemeManager.fallbackOneDark.windowBackground.nsColor)
        #expect(settingsWindow.isOpaque == true)
        #expect(views(of: NSVisualEffectView.self, in: main.railView).isEmpty)
        #expect(views(of: NSVisualEffectView.self, in: main.detailsPanelView).isEmpty)
        #expect(settingsController.sidebarBackdrop.activeVisualEffectView == nil)
        #expect(palette.materialBackdrop.activeVisualEffectView == nil)

        // 5. Reduce Motion disables breathing animation on StatusDotView!
        let dot = StatusDotView(diameter: 6)
        var reduceMotion = true
        dot.reduceMotionProvider = { reduceMotion }
        dot.configure(color: ThemeManager.inkMist.warning.nsColor, breathing: true)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)
        reduceMotion = false
        dot.configure(color: ThemeManager.inkMist.warning.nsColor, breathing: true)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) != nil)
    }
}

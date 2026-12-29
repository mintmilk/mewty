import AppKit
import Foundation
import GhosttyTerminal
import OSLog

/// Owns the single shared `TerminalController` (`ghostty_app_t`) for the entire Mewty process.
/// Sharing one controller across all tabs minimizes font atlas, config, and runtime overhead.
@MainActor
public final class GhosttyRuntime {
    private static let _shared = GhosttyRuntime()

    public static var shared: GhosttyRuntime { _shared }

    /// Lightweight mirror of the loaded Ghostty user-config `font-family` so overlays can
    /// read it without forcing `GhosttyRuntime.shared` initialization in pure UI tests.
    public private(set) static var cachedUserConfigFontFamily: String?

    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "GhosttyRuntime")

    public let controller: TerminalController
    public private(set) var loadedConfigFiles: [URL]
    public private(set) var droppedConfigLines: [GhosttyDroppedConfigLine]
    public private(set) var userConfigFontFamily: String?
    public private(set) var currentTheme: MewtyTheme
    public private(set) var currentSettings: MewtySettingsValues

    public var backgroundColor: NSColor {
        currentTheme.terminalBackground.nsColor
    }

    /// Relative luminance polarity so window chrome matches the terminal's theme.
    public var isDarkBackground: Bool {
        currentTheme.isDark
    }

    internal init(
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared
    ) {
        Self.cleanupManagedConfigsIfSoleInstance()

        let initial = GhosttyConfigLoader.buildMergedConfig()
        loadedConfigFiles = initial.loadedUserFiles
        droppedConfigLines = []
        let parsedFont = GhosttyConfigLoader.extractFontFamily(from: initial.mergedConfig)
        userConfigFontFamily = parsedFont
        Self.cachedUserConfigFontFamily = parsedFont

        let initialTheme = themeManager.activeTheme
        let initialSettings = settings.values
        currentTheme = initialTheme
        currentSettings = initialSettings

        let themeConfig = initialTheme.makeGhosttyConfiguration(
            opacityOverridePercent: initialSettings.clampedBackgroundOpacityPercent
        )
        let terminalTheme = TerminalTheme(light: themeConfig, dark: themeConfig)
        let overrides = initialSettings.makeGhosttyOverrides(
            respectingUserConfig: !initial.loadedUserFiles.isEmpty
        )

        let ctrl = TerminalController(
            configSource: .generated(initial.mergedConfig),
            theme: terminalTheme,
            terminalConfiguration: overrides
        )
        controller = ctrl

        if ctrl.lastConfigurationIssue != nil {
            _ = loadMergedAndSanitizedConfig(
                prebuilt: initial,
                alreadyAttempted: true,
                context: "startup"
            )
        } else {
            syncColorSchemeWithSystem()
        }
    }

    /// Hot-reloads terminal colors, 16-color palette, cursor/selection, and opacity across
    /// all open Ghostty surfaces without restarting any shell or agent session.
    public func applyTheme(_ theme: MewtyTheme) {
        currentTheme = theme
        let cfg = theme.makeGhosttyConfiguration(
            opacityOverridePercent: currentSettings.clampedBackgroundOpacityPercent
        )
        let terminalTheme = TerminalTheme(light: cfg, dark: cfg)
        _ = controller.setTheme(terminalTheme)
        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning("Theme \(theme.name, privacy: .public) reported Ghostty diagnostic: \(issue, privacy: .public)")
        }
        syncColorSchemeWithSystem()
    }

    /// Hot-reloads font, cursor, padding, scrollback, clipboard, and opacity settings live,
    /// preserving lossless user `~/.config/ghostty/config` inheritance and coalescing
    /// unchanged overrides/opacity to avoid redundant Ghostty reloads.
    public func applySettings(_ settings: MewtySettingsValues) {
        let previousOpacity = currentSettings.clampedBackgroundOpacityPercent
        let nextOpacity = settings.clampedBackgroundOpacityPercent
        let opacityChanged = previousOpacity != nextOpacity
        currentSettings = settings

        let overrides = settings.makeGhosttyOverrides(
            respectingUserConfig: !loadedConfigFiles.isEmpty
        )
        if overrides != controller.terminalConfiguration {
            _ = controller.setTerminalConfiguration(overrides)
        }

        if opacityChanged {
            let cfg = currentTheme.makeGhosttyConfiguration(
                opacityOverridePercent: nextOpacity
            )
            let nextTheme = TerminalTheme(light: cfg, dark: cfg)
            if nextTheme != controller.theme {
                _ = controller.setTheme(nextTheme)
            }
        }

        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning("Settings update reported Ghostty diagnostic: \(issue, privacy: .public)")
        }
    }

    public func syncColorSchemeWithSystem() {
        let scheme: TerminalColorScheme = currentTheme.isDark ? .dark : .light
        controller.setColorScheme(scheme)
    }

    /// Removes generated Ghostty config files in `TerminalController.managedConfigDirectory`
    /// when this is the only running instance of the current bundle (safe on startup before
    /// creating a controller and on application termination).
    public static func cleanupManagedConfigsIfSoleInstance() {
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if running.count > 1 {
                return
            }
        }
        let dir = TerminalController.managedConfigDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Hot-reloads the user's local Ghostty configuration (`⌘⇧,` — Ghostty's `reload_config`),
    /// coalescing updated Mewty settings and active theme in one pass to avoid redundant reloads.
    @discardableResult
    public func reloadUserConfiguration(
        settings updatedSettings: MewtySettingsValues? = nil,
        theme updatedTheme: MewtyTheme? = nil
    ) -> Bool {
        if let updatedSettings {
            currentSettings = updatedSettings
        }
        if let updatedTheme {
            currentTheme = updatedTheme
        }

        let ok = loadMergedAndSanitizedConfig(context: "reload")

        let overrides = currentSettings.makeGhosttyOverrides(
            respectingUserConfig: !loadedConfigFiles.isEmpty
        )
        if overrides != controller.terminalConfiguration {
            _ = controller.setTerminalConfiguration(overrides)
        }

        let cfg = currentTheme.makeGhosttyConfiguration(
            opacityOverridePercent: currentSettings.clampedBackgroundOpacityPercent
        )
        let nextTheme = TerminalTheme(light: cfg, dark: cfg)
        if nextTheme != controller.theme {
            _ = controller.setTheme(nextTheme)
        }
        syncColorSchemeWithSystem()
        return ok
    }

    // MARK: - Shared Merge & Sanitization Helper

    @discardableResult
    private func loadMergedAndSanitizedConfig(
        prebuilt: GhosttyConfigBuildResult? = nil,
        alreadyAttempted: Bool = false,
        context: String
    ) -> Bool {
        let built = prebuilt ?? GhosttyConfigLoader.buildMergedConfig()
        loadedConfigFiles = built.loadedUserFiles
        droppedConfigLines = []

        if !alreadyAttempted, controller.updateConfigSource(.generated(built.mergedConfig)) {
            let parsedFont = GhosttyConfigLoader.extractFontFamily(from: built.mergedConfig)
            userConfigFontFamily = parsedFont
            Self.cachedUserConfigFontFamily = parsedFont
            syncColorSchemeWithSystem()
            return true
        }

        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning(
                "Ghostty config had diagnostics during \(context, privacy: .public); sanitizing offending lines: \(issue, privacy: .public)"
            )
        }

        let sanitized = GhosttyConfigLoader.sanitize(
            configText: built.mergedConfig,
            loadedUserFiles: built.loadedUserFiles
        )
        droppedConfigLines = sanitized.droppedLines
        let parsedFont = GhosttyConfigLoader.extractFontFamily(from: sanitized.mergedConfig)
        userConfigFontFamily = parsedFont
        Self.cachedUserConfigFontFamily = parsedFont
        for dropped in sanitized.droppedLines {
            Self.logger.notice(
                "Dropped incompatible Ghostty config line (\(context, privacy: .public)): \(dropped.line, privacy: .public) -> \(dropped.diagnostics.joined(separator: "; "), privacy: .public)"
            )
        }

        let ok = controller.updateConfigSource(.generated(sanitized.mergedConfig))
        syncColorSchemeWithSystem()
        return ok
    }
}

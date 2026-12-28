import AppKit
import Foundation
import GhosttyTerminal
import OSLog

/// Owns the single shared `TerminalController` (`ghostty_app_t`) for the entire Mewty process.
/// Sharing one controller across all tabs minimizes font atlas, config, and runtime overhead.
@MainActor
public final class GhosttyRuntime {
    public static let shared = GhosttyRuntime()

    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "GhosttyRuntime")

    public let controller: TerminalController
    public private(set) var loadedConfigFiles: [URL]
    public private(set) var droppedConfigLines: [GhosttyDroppedConfigLine]
    public private(set) var currentTheme: MewtyTheme
    public private(set) var currentSettings: MewtySettingsValues

    public var backgroundColor: NSColor {
        currentTheme.terminalBackground.nsColor
    }

    /// Relative luminance heuristic so window chrome matches the terminal's theme polarity.
    public var isDarkBackground: Bool {
        currentTheme.isDark
    }

    private init() {
        let initial = GhosttyConfigLoader.buildMergedConfig()
        loadedConfigFiles = initial.loadedUserFiles
        droppedConfigLines = []

        let initialTheme = ThemeManager.shared.activeTheme
        let initialSettings = MewtySettings.shared.values
        currentTheme = initialTheme
        currentSettings = initialSettings

        let themeConfig = initialTheme.makeGhosttyConfiguration(
            opacityOverridePercent: initialSettings.backgroundOpacityPercent
        )
        let terminalTheme = TerminalTheme(light: themeConfig, dark: themeConfig)

        let ctrl = TerminalController(
            configSource: .generated(initial.mergedConfig),
            theme: terminalTheme,
            terminalConfiguration: initialSettings.makeGhosttyOverrides()
        )

        if let issue = ctrl.lastConfigurationIssue {
            Self.logger.warning("Initial Ghostty config had diagnostics; sanitizing offending lines: \(issue, privacy: .public)")
            let sanitized = GhosttyConfigLoader.sanitize(
                configText: initial.mergedConfig,
                loadedUserFiles: initial.loadedUserFiles
            )
            droppedConfigLines = sanitized.droppedLines
            for dropped in sanitized.droppedLines {
                Self.logger.notice("Dropped incompatible Ghostty config line: \(dropped.line, privacy: .public) -> \(dropped.diagnostics.joined(separator: "; "), privacy: .public)")
            }
            _ = ctrl.updateConfigSource(.generated(sanitized.mergedConfig))
        }

        controller = ctrl
        syncColorSchemeWithSystem()
    }

    /// Hot-reloads terminal colors, 16-color palette, cursor/selection, and opacity across
    /// all open Ghostty surfaces without restarting any shell or agent session.
    public func applyTheme(_ theme: MewtyTheme) {
        currentTheme = theme
        let cfg = theme.makeGhosttyConfiguration(
            opacityOverridePercent: currentSettings.backgroundOpacityPercent
        )
        let terminalTheme = TerminalTheme(light: cfg, dark: cfg)
        _ = controller.setTheme(terminalTheme)
        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning("Theme \(theme.name, privacy: .public) reported Ghostty diagnostic: \(issue, privacy: .public)")
        }
        syncColorSchemeWithSystem()
    }

    /// Hot-reloads font, cursor, padding, scrollback, clipboard, and opacity settings live.
    public func applySettings(_ settings: MewtySettingsValues) {
        let opacityChanged = currentSettings.backgroundOpacityPercent != settings.backgroundOpacityPercent
        currentSettings = settings
        _ = controller.setTerminalConfiguration(settings.makeGhosttyOverrides())
        if opacityChanged {
            let cfg = currentTheme.makeGhosttyConfiguration(
                opacityOverridePercent: settings.backgroundOpacityPercent
            )
            _ = controller.setTheme(TerminalTheme(light: cfg, dark: cfg))
        }
        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning("Settings update reported Ghostty diagnostic: \(issue, privacy: .public)")
        }
    }

    public func syncColorSchemeWithSystem() {
        let scheme: TerminalColorScheme = currentTheme.isDark ? .dark : .light
        controller.setColorScheme(scheme)
    }

    /// Hot-reloads the user's local Ghostty configuration (`⌘⇧,` — Ghostty's `reload_config`),
    /// re-sanitizing any incompatible lines and re-applying active Mewty overrides & theme.
    @discardableResult
    public func reloadUserConfiguration() -> Bool {
        let rebuilt = GhosttyConfigLoader.buildMergedConfig()
        loadedConfigFiles = rebuilt.loadedUserFiles
        droppedConfigLines = []

        if controller.updateConfigSource(.generated(rebuilt.mergedConfig)) {
            syncColorSchemeWithSystem()
            return true
        }

        let sanitized = GhosttyConfigLoader.sanitize(
            configText: rebuilt.mergedConfig,
            loadedUserFiles: rebuilt.loadedUserFiles
        )
        droppedConfigLines = sanitized.droppedLines
        for dropped in sanitized.droppedLines {
            Self.logger.notice("Dropped incompatible Ghostty config line on reload: \(dropped.line, privacy: .public)")
        }
        let ok = controller.updateConfigSource(.generated(sanitized.mergedConfig))
        syncColorSchemeWithSystem()
        return ok
    }
}

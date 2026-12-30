import AppKit
import Foundation
import GhosttyTerminal
import OSLog

/// Owns the single shared `TerminalController` (`ghostty_app_t`) for the entire Mewty process.
/// Sharing one controller across all tabs minimizes font atlas, config, and runtime overhead.
///
/// Startup, preflight sanitization, hot-reload, and settings preview all consume the same
/// pre-expanded user Ghostty configuration and real libghostty read-back values.
@MainActor
public final class GhosttyRuntime {
    private static let _shared = GhosttyRuntime()

    public static var shared: GhosttyRuntime { _shared }

    /// Lightweight mirrors of the loaded Ghostty user-config font family & size so overlays and
    /// Settings previews can show real inherited values without forcing `GhosttyRuntime.shared`
    /// initialization in pure UI tests.
    public private(set) static var cachedUserConfigFontFamily: String?
    public private(set) static var cachedUserConfigFontSize: Double?
    public private(set) static var cachedDefaultGhosttyFontSize: Double = MewtySettingsValues.defaultFallbackFontSize

    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "GhosttyRuntime")

    public let controller: TerminalController
    public private(set) var loadedConfigFiles: [URL]
    public private(set) var droppedConfigLines: [GhosttyDroppedConfigLine]
    public private(set) var userConfigFontFamily: String?
    /// Real inherited `font-size` read back from `libghostty` when user Ghostty config (or its
    /// expanded includes) sets `font-size`; `nil` when user config leaves `font-size` unset.
    public private(set) var userConfigFontSize: Double?
    /// Ghostty's own built-in default `font-size` read back from `libghostty`.
    public private(set) var defaultGhosttyFontSize: Double
    public private(set) var currentTheme: MewtyTheme
    public private(set) var currentSettings: MewtySettingsValues

    private let userConfigFilesOverride: [URL]?
    private let homeDirectory: URL
    private let updatesSharedCache: Bool

    public var backgroundColor: NSColor {
        currentTheme.terminalBackground.nsColor
    }

    /// Effective font family and where it came from (Mewty override, user Ghostty config, or Ghostty default).
    public func effectiveFontFamily(for settings: MewtySettingsValues) -> (value: String, source: GhosttyValueSource) {
        let explicit = settings.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return (explicit, .mewtyOverride)
        }
        if let inherited = userConfigFontFamily, !inherited.isEmpty {
            return (inherited, .ghosttyConfig)
        }
        return ("System Mono", .ghosttyDefault)
    }

    /// Effective font size and where it came from (never spoofing local default 13 as an inherited Ghostty value).
    public func effectiveFontSize(for settings: MewtySettingsValues) -> (value: Double, source: GhosttyValueSource) {
        if let explicit = settings.clampedFontSize {
            return (explicit, .mewtyOverride)
        }
        if let inherited = userConfigFontSize {
            return (inherited, .ghosttyConfig)
        }
        return (defaultGhosttyFontSize, .ghosttyDefault)
    }

    /// Reads real finalized Ghostty runtime values directly from the controller's active rendered config.
    public func readEffectiveRuntimeValues() -> GhosttyEffectiveConfigValues {
        GhosttyConfigLoader.readEffectiveValues(from: controller.renderedConfig)
    }

    internal init(
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared,
        userConfigFiles: [URL]? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.userConfigFilesOverride = userConfigFiles
        self.homeDirectory = homeDirectory
        self.updatesSharedCache = (userConfigFiles == nil)

        if userConfigFiles == nil {
            Self.cleanupManagedConfigsIfSoleInstance()
        }

        let initial = GhosttyConfigLoader.buildMergedConfig(
            userFiles: userConfigFiles,
            homeDirectory: homeDirectory
        )
        loadedConfigFiles = initial.loadedUserFiles
        droppedConfigLines = initial.droppedLines
        userConfigFontFamily = GhosttyConfigLoader.extractFontFamily(from: initial.expandedUserConfig)
        userConfigFontSize = nil
        defaultGhosttyFontSize = MewtySettingsValues.defaultFallbackFontSize

        let initialTheme = themeManager.activeTheme
        let initialSettings = settings.values
        currentTheme = initialTheme
        currentSettings = initialSettings

        let themeConfig = initialTheme.makeGhosttyConfiguration()
        let terminalTheme = TerminalTheme(light: themeConfig, dark: themeConfig)
        let overrides = initialSettings.makeGhosttyOverrides()

        let ctrl = TerminalController(
            configSource: .generated(initial.mergedConfig),
            theme: terminalTheme,
            terminalConfiguration: overrides
        )
        controller = ctrl

        // `ghostty_init` has now completed via `TerminalController`; read back real Ghostty defaults
        // and inherited user-config font size from libghostty.
        if let libDefault = GhosttyConfigLoader.readGhosttyDefaultValues().fontSize {
            defaultGhosttyFontSize = Double(libDefault)
        }

        if ctrl.lastConfigurationIssue != nil {
            _ = loadMergedAndSanitizedConfig(
                prebuilt: initial,
                alreadyAttempted: true,
                context: "startup"
            )
        } else {
            refreshInheritedValues(fromExpandedUserConfig: initial.expandedUserConfig)
            syncColorSchemeWithSystem()
        }
    }

    /// Hot-reloads terminal colors, 16-color palette, and cursor/selection across
    /// all open Ghostty surfaces without restarting any shell or agent session.
    public func applyTheme(_ theme: MewtyTheme) {
        currentTheme = theme
        let cfg = theme.makeGhosttyConfiguration()
        let terminalTheme = TerminalTheme(light: cfg, dark: cfg)
        _ = controller.setTheme(terminalTheme)
        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning("Theme \(theme.name, privacy: .public) reported Ghostty diagnostic: \(issue, privacy: .public)")
        }
        syncColorSchemeWithSystem()
    }

    /// Hot-reloads explicit font/font-size overrides plus Mewty-owned cursor blink and scrollback
    /// live, preserving user Ghostty config inheritance for unset font/font-size and coalescing
    /// unchanged overrides to avoid redundant Ghostty reloads.
    ///
    /// Note: in libghostty, `font-family`, `font-size`, and `cursor-style-blink` hot-reload on
    /// existing surfaces; `scrollback-limit` updates controller config immediately and applies to
    /// newly created surfaces without restarting existing PTYs.
    public func applySettings(_ settings: MewtySettingsValues) {
        currentSettings = settings

        let overrides = settings.makeGhosttyOverrides()
        if overrides != controller.terminalConfiguration {
            _ = controller.setTerminalConfiguration(overrides)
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

        let overrides = currentSettings.makeGhosttyOverrides()
        if overrides != controller.terminalConfiguration {
            _ = controller.setTerminalConfiguration(overrides)
        }

        let cfg = currentTheme.makeGhosttyConfiguration()
        let nextTheme = TerminalTheme(light: cfg, dark: cfg)
        if nextTheme != controller.theme {
            _ = controller.setTheme(nextTheme)
        }
        syncColorSchemeWithSystem()
        return ok
    }

    // MARK: - Shared Merge, Sanitization & Inherited Value Inspection

    @discardableResult
    private func loadMergedAndSanitizedConfig(
        prebuilt: GhosttyConfigBuildResult? = nil,
        alreadyAttempted: Bool = false,
        context: String
    ) -> Bool {
        let built = prebuilt ?? GhosttyConfigLoader.buildMergedConfig(
            userFiles: userConfigFilesOverride,
            homeDirectory: homeDirectory
        )
        loadedConfigFiles = built.loadedUserFiles
        droppedConfigLines = built.droppedLines

        if !alreadyAttempted, controller.updateConfigSource(.generated(built.mergedConfig)) {
            refreshInheritedValues(fromExpandedUserConfig: built.expandedUserConfig)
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
            loadedUserFiles: built.loadedUserFiles,
            sourceLines: built.sourceLines,
            priorDroppedLines: built.droppedLines,
            expandedUserConfig: built.expandedUserConfig
        )
        droppedConfigLines = sanitized.droppedLines
        for dropped in sanitized.droppedLines {
            let loc = [dropped.sourceFile?.lastPathComponent, dropped.lineNumber.map { ":\($0)" }]
                .compactMap { $0 }
                .joined()
            Self.logger.notice(
                "Dropped incompatible Ghostty config line (\(context, privacy: .public) \(loc, privacy: .public)): \(dropped.line, privacy: .public) -> \(dropped.diagnostics.joined(separator: "; "), privacy: .public)"
            )
        }

        let ok = controller.updateConfigSource(.generated(sanitized.mergedConfig))
        refreshInheritedValues(fromExpandedUserConfig: sanitized.expandedUserConfig)
        syncColorSchemeWithSystem()
        return ok
    }

    /// Reads inherited `font-family` and `font-size` from the exact sanitized, pre-expanded user
    /// config using real `libghostty` so Settings UI & preview match runtime truth.
    private func refreshInheritedValues(fromExpandedUserConfig expandedUserConfig: String) {
        let parsedFont = GhosttyConfigLoader.extractFontFamily(from: expandedUserConfig)
        userConfigFontFamily = parsedFont

        if Self.configExplicitlySetsFontSize(expandedUserConfig),
           let effectiveSize = GhosttyConfigLoader.readEffectiveValues(from: expandedUserConfig).fontSize
        {
            userConfigFontSize = Double(effectiveSize)
        } else {
            userConfigFontSize = nil
        }

        if updatesSharedCache {
            Self.cachedUserConfigFontFamily = userConfigFontFamily
            Self.cachedUserConfigFontSize = userConfigFontSize
            Self.cachedDefaultGhosttyFontSize = defaultGhosttyFontSize
        }
    }

    /// Distinguishes an explicit `font-size = ...` inside the expanded user Ghostty config from
    /// Ghostty's built-in fallback default.
    private static func configExplicitlySetsFontSize(_ configText: String) -> Bool {
        for rawLine in configText.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let eqIdx = trimmed.firstIndex(of: "=")
            else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            if key == "font-size" {
                let value = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return true }
            }
        }
        return false
    }
}

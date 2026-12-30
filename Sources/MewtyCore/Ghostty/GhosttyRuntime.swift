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

    static let inheritedFontDidChange = Notification.Name("MewtyInheritedFontDidChange")

    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "GhosttyRuntime")

    public let controller: TerminalController
    public private(set) var loadedConfigFiles: [URL]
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
    private nonisolated(unsafe) var observers: [any NSObjectProtocol] = []

    public var backgroundColor: NSColor {
        currentTheme.terminalBackground.nsColor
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

    internal init(
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared,
        userConfigFiles: [URL]? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.userConfigFilesOverride = userConfigFiles
        self.homeDirectory = homeDirectory

        if userConfigFiles == nil {
            Self.cleanupManagedConfigsIfSoleInstance()
        }

        let initial = GhosttyConfigLoader.buildMergedConfig(
            userFiles: userConfigFiles,
            homeDirectory: homeDirectory
        )
        loadedConfigFiles = initial.loadedUserFiles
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
            Self.logDroppedLines(initial.droppedLines, context: "startup")
            refreshInheritedValues(fromExpandedUserConfig: initial.expandedUserConfig)
        }

        installObservers(settings: settings, themeManager: themeManager)
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installObservers(settings: MewtySettings, themeManager: ThemeManager) {
        let nc = NotificationCenter.default
        let settingsObserver = nc.addObserver(
            forName: .mewtySettingsDidChange,
            object: settings,
            queue: nil
        ) { [weak self, weak settings] _ in
            guard let self, let settings else { return }
            let sync: @MainActor () -> Void = {
                let latest = settings.values
                guard latest != self.currentSettings else { return }
                if latest.matchesExcludingThemePreferences(self.currentSettings) {
                    self.currentSettings = latest
                    return
                }
                self.applySettings(latest)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(sync)
            } else {
                Task { @MainActor in sync() }
            }
        }
        let themeObserver = nc.addObserver(
            forName: .mewtyThemeDidChange,
            object: themeManager,
            queue: nil
        ) { [weak self, weak themeManager] _ in
            guard let self, let themeManager else { return }
            let sync: @MainActor () -> Void = {
                let nextTheme = themeManager.activeTheme
                guard nextTheme != self.currentTheme else { return }
                self.applyTheme(nextTheme)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(sync)
            } else {
                Task { @MainActor in sync() }
            }
        }
        observers = [settingsObserver, themeObserver]
    }

    /// Hot-reloads terminal colors, 16-color palette, and cursor/selection across
    /// all open Ghostty surfaces without restarting any shell or agent session.
    public func applyTheme(_ theme: MewtyTheme) {
        currentTheme = theme
        let cfg = theme.makeGhosttyConfiguration()
        let terminalTheme = TerminalTheme(light: cfg, dark: cfg)
        _ = controller.setTheme(terminalTheme)
        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning("Theme \(theme.name, privacy: .public) reported Ghostty diagnostic: \(issue, privacy: .private)")
        }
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
            Self.logger.warning("Settings update reported Ghostty diagnostic: \(issue, privacy: .private)")
        }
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

        let oldFont = (userConfigFontFamily, userConfigFontSize)
        let ok = loadMergedAndSanitizedConfig(context: "reload")
        if oldFont != (userConfigFontFamily, userConfigFontSize) {
            NotificationCenter.default.post(name: Self.inheritedFontDidChange, object: self)
        }

        let overrides = currentSettings.makeGhosttyOverrides()
        if overrides != controller.terminalConfiguration {
            _ = controller.setTerminalConfiguration(overrides)
        }

        let cfg = currentTheme.makeGhosttyConfiguration()
        let nextTheme = TerminalTheme(light: cfg, dark: cfg)
        if nextTheme != controller.theme {
            _ = controller.setTheme(nextTheme)
        }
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

        if !alreadyAttempted, controller.updateConfigSource(.generated(built.mergedConfig)) {
            Self.logDroppedLines(built.droppedLines, context: context)
            refreshInheritedValues(fromExpandedUserConfig: built.expandedUserConfig)
            return true
        }

        if let issue = controller.lastConfigurationIssue {
            Self.logger.warning(
                "Ghostty config had diagnostics during \(context, privacy: .public); sanitizing offending lines: \(issue, privacy: .private)"
            )
        }

        let sanitized = GhosttyConfigLoader.sanitize(
            configText: built.mergedConfig,
            loadedUserFiles: built.loadedUserFiles,
            sourceLines: built.sourceLines,
            priorDroppedLines: built.droppedLines,
            expandedUserConfig: built.expandedUserConfig
        )
        Self.logDroppedLines(sanitized.droppedLines, context: context)

        let ok = controller.updateConfigSource(.generated(sanitized.mergedConfig))
        refreshInheritedValues(fromExpandedUserConfig: sanitized.expandedUserConfig)
        return ok
    }

    private static func logDroppedLines(_ lines: [GhosttyDroppedConfigLine], context: String) {
        for dropped in lines {
            let loc = [dropped.sourceFile?.lastPathComponent, dropped.lineNumber.map { ":\($0)" }]
                .compactMap { $0 }
                .joined()
            let key = GhosttyConfigLoader.parseKeyValueLine(dropped.line)?.key ?? "unknown"
            logger.notice("Dropped Ghostty option \(key, privacy: .public) in \(loc, privacy: .public) during \(context, privacy: .public)")
        }
    }

    /// Reads inherited `font-family` and `font-size` from the exact sanitized, pre-expanded user
    /// config using real `libghostty` so Settings UI & preview match runtime truth.
    private func refreshInheritedValues(fromExpandedUserConfig expandedUserConfig: String) {
        userConfigFontFamily = GhosttyConfigLoader.extractFontFamily(from: expandedUserConfig)

        if Self.configExplicitlySetsFontSize(expandedUserConfig),
           let effectiveSize = GhosttyConfigLoader.readEffectiveValues(from: expandedUserConfig).fontSize
        {
            userConfigFontSize = Double(effectiveSize)
        } else {
            userConfigFontSize = nil
        }
    }

    /// Distinguishes an explicit `font-size = ...` inside the expanded user Ghostty config from
    /// Ghostty's built-in fallback default.
    private static func configExplicitlySetsFontSize(_ configText: String) -> Bool {
        for rawLine in configText.split(whereSeparator: \.isNewline) {
            if let parsed = GhosttyConfigLoader.parseKeyValueLine(rawLine),
               parsed.key == "font-size", !parsed.value.isEmpty
            {
                return true
            }
        }
        return false
    }
}

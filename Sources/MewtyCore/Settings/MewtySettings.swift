import Foundation
import GhosttyTerminal
import OSLog

private let settingsLogger = Logger(subsystem: "dev.mewty.terminal", category: "MewtySettings")

public extension Notification.Name {
    static let mewtySettingsDidChange = Notification.Name("dev.mewty.settingsDidChange")
}

// MARK: - Settings Navigation Sections

public enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general
    case terminal
    case appearance
    case workspace
    case agents
    case advanced

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .terminal: "Terminal"
        case .appearance: "Appearance"
        case .workspace: "Workspace"
        case .agents: "Agents"
        case .advanced: "Shortcuts & Advanced"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "hexagon"
        case .terminal: "terminal"
        case .appearance: "paintpalette"
        case .workspace: "square.grid.2x2"
        case .agents: "cpu"
        case .advanced: "wrench.and.screwdriver"
        }
    }

    /// Maps current and legacy raw values (from earlier 10-section layouts) to a valid section.
    public static func fromStoredRawValue(_ raw: String) -> SettingsSection? {
        if let direct = SettingsSection(rawValue: raw) {
            return direct
        }
        switch raw {
        case "controls": return .general
        case "shell": return .terminal
        case "editor", "view", "recipes": return .workspace
        case "keyBindings": return .advanced
        default: return nil
        }
    }

    /// Search keywords matched by the Settings sidebar live search box.
    public var searchKeywords: [String] {
        switch self {
        case .general:
            ["general", "startup", "quit", "close", "closing", "confirm", "confirmation", "idle", "window", "application", "clipboard", "copy", "select", "paste", "protection"]
        case .terminal:
            ["terminal", "shell", "zsh", "bash", "program", "custom", "start", "working directory", "cwd", "inherit", "term", "xterm", "256color", "integration", "osc", "prompt", "jump", "highlight", "seconds", "option", "alt", "macos", "scrollback"]
        case .appearance:
            ["appearance", "theme", "themes", "color", "swatch", "palette", "light", "dark", "separated", "system", "mode", "font", "typography", "preview", "size", "cursor", "blink", "spacing", "padding", "thicken", "block", "bar", "underline", "jetbrains", "monospace", "retina"]
        case .workspace:
            ["workspace", "view", "sidebar", "rail", "chrome", "details", "width", "tabs", "shortcut", "numbers", "title", "status", "indicator", "dot", "glow", "minimal", "accent", "bar", "launch", "editor", "preferred", "vscode", "cursor", "zed", "windsurf", "xcode", "click", "file", "finder", "info", "recipes", "snapshot", "starter", "save", "delete"]
        case .agents:
            ["agents", "workflow", "launch", "default", "claude", "codex", "pi", "agy", "antigravity", "integration", "integrations", "sleep", "awake", "background", "alerts", "notification", "notifications", "notify", "banner", "banners", "badge", "completed", "complete", "finished", "intervention", "sound", "dock", "bell", "tracking", "session", "transcript", "transcripts", "subagent", "kqueue", "discover", "config", "home", "directory", "sessions", "claude_config_dir", "codex_home", "cli", "ready", "basic", "missing"]
        case .advanced:
            ["advanced", "shortcuts", "key bindings", "hotkey", "keyboard", "cmd", "palette", "switcher", "inbox", "zoom", "clear", "fullscreen", "config", "ghostty", "reload", "json", "reset", "maintenance", "storage", "files", "reveal", "themes", "diagnostics"]
        }
    }
}

// MARK: - Option Enums

public enum WorkingDirectoryInheritance: String, CaseIterable, Codable, Sendable {
    case inheritActiveTab
    case homeDirectory
    case customPath

    public var displayTitle: String {
        switch self {
        case .inheritActiveTab: "Inherit Active Tab"
        case .homeDirectory: "Home Directory"
        case .customPath: "Custom Path"
        }
    }
}

public enum ExternalEditorApp: String, CaseIterable, Codable, Sendable {
    case vsCode
    case cursor
    case zed
    case windsurf
    case xcode
    case finder

    public var displayTitle: String {
        switch self {
        case .vsCode: "VS Code"
        case .cursor: "Cursor"
        case .zed: "Zed"
        case .windsurf: "Windsurf"
        case .xcode: "Xcode"
        case .finder: "Finder"
        }
    }

    public var bundleIdentifier: String? {
        switch self {
        case .vsCode: "com.microsoft.VSCode"
        case .cursor: "com.todesktop.230313mzl4w4u92"
        case .zed: "dev.zed.Zed"
        case .windsurf: "com.exafunction.windsurf"
        case .xcode: "com.apple.dt.Xcode"
        case .finder: nil
        }
    }
}

public enum FileClickBehavior: String, CaseIterable, Codable, Sendable {
    case copyPath
    case openInEditor
    case revealInFinder

    public var displayTitle: String {
        switch self {
        case .copyPath: "Copy Path"
        case .openInEditor: "Open in Editor"
        case .revealInFinder: "Reveal in Finder"
        }
    }
}

public enum MewtyCursorStyle: String, CaseIterable, Codable, Sendable {
    case block
    case bar
    case underline

    public var displayTitle: String {
        switch self {
        case .block: "Block"
        case .bar: "Bar"
        case .underline: "Underline"
        }
    }

    public var ghosttyStyle: TerminalCursorStyle {
        switch self {
        case .block: .block
        case .bar: .bar
        case .underline: .underline
        }
    }
}

public enum TabStatusIndicatorStyle: String, CaseIterable, Codable, Sendable {
    case glowDot
    case minimalDot
    case accentBar

    public var displayTitle: String {
        switch self {
        case .glowDot: "Glow Dot"
        case .minimalDot: "Minimal Dot"
        case .accentBar: "Accent Bar"
        }
    }
}

// MARK: - Serializable Settings Payload

/// Every setting, with its default. The property names are the keys in the settings file.
public struct MewtySettingsValues: Codable, Equatable, Sendable {
    public static let currentSchemaVersion: Int = 2

    public enum GhosttyOverrideKey {
        public static let fontSize = "fontSize"
        public static let fontThicken = "fontThicken"
        public static let cursorStyle = "cursorStyle"
        public static let cursorBlink = "cursorBlink"
        public static let windowPaddingX = "windowPaddingX"
        public static let windowPaddingY = "windowPaddingY"
        public static let optionAsAlt = "optionAsAlt"
        public static let shellIntegration = "shellIntegration"
        public static let scrollbackLimitMB = "scrollbackLimitMB"
        public static let copyOnSelect = "copyOnSelect"
        public static let pasteProtection = "pasteProtection"
        public static let termValue = "termValue"
    }

    // Schema
    public var settingsSchemaVersion: Int = MewtySettingsValues.currentSchemaVersion

    // General
    public var quitWhenLastWindowClosed: Bool = true
    public var confirmBeforeClosingActiveTabs: Bool = true
    public var ignoreIdleAgentsOnClose: Bool = false
    public var externalEditor: ExternalEditorApp = .vsCode

    // Shell
    public var customShellPath: String = ""
    public var workingDirectoryMode: WorkingDirectoryInheritance = .inheritActiveTab
    public var customWorkingDirectory: String = ""
    public var termValue: String = "xterm-ghostty"
    public var shellIntegration: Bool = true
    public var optionAsAlt: Bool = true
    public var scrollbackLimitMB: Int = 5

    // Input & Clipboard
    public var copyOnSelect: Bool = false
    public var pasteProtection: Bool = false

    // Editor
    public var clickFileBehavior: FileClickBehavior = .copyPath
    public var promptJumpHighlightSeconds: Double = 2.2

    // Agents
    public var defaultAgent: String = AgentKind.claude.rawValue
    public var preventSleepWhileProcessing: Bool = true
    public var notifyWhenWaitingInput: Bool = true
    public var notifyWhenCompleted: Bool = true
    public var notificationSoundEnabled: Bool = true
    public var showDockBadge: Bool = true
    public var autoDiscoverTranscriptPrompts: Bool = true
    public var claudeConfigDir: String = ""
    public var codexHomeDir: String = ""

    // View
    public var showSidebarOnLaunch: Bool = true
    public var showDetailsPanelOnLaunch: Bool = false
    public var sidebarWidth: Double = 188
    public var detailsPanelWidth: Double = 220
    public var showTabShortcutNumbers: Bool = true
    public var allowProgramsToSetTitle: Bool = false
    public var statusIndicatorStyle: TabStatusIndicatorStyle = .glowDot

    // Appearance — Theme Preferences
    public var themeFollowsSystem: Bool = true
    public var selectedThemeName: String = ThemeManager.defaultDarkThemeName
    public var lightThemeName: String = ThemeManager.defaultLightThemeName
    public var darkThemeName: String = ThemeManager.defaultDarkThemeName
    public var hasInitializedThemePreferences: Bool = false

    // Appearance — Typography / Cursor / Spacing
    public var fontFamily: String = ""
    public var fontSize: Double = 13
    public var fontThicken: Bool = false
    public var cursorStyle: MewtyCursorStyle = .block
    public var cursorBlink: Bool = false
    public var windowPaddingX: Int = 10
    public var windowPaddingY: Int = 8
    @SortedInFile public var customizedGhosttyKeys: Set<String> = []

    public init() {}

    public var resolvedDefaultAgent: AgentKind {
        AgentKind(rawValue: defaultAgent) ?? AgentClassifier.parseAgentAlias(defaultAgent) ?? .claude
    }

    /// Returns `true` when every non-theme preference field matches `other`, allowing UI
    /// observers to avoid full section rebuilds when only `ThemeManager` slot fields changed.
    public func matchesExcludingThemePreferences(_ other: MewtySettingsValues) -> Bool {
        var lhs = self
        var rhs = other
        lhs.themeFollowsSystem = false
        lhs.selectedThemeName = ""
        lhs.lightThemeName = ""
        lhs.darkThemeName = ""
        lhs.hasInitializedThemePreferences = false
        rhs.themeFollowsSystem = false
        rhs.selectedThemeName = ""
        rhs.lightThemeName = ""
        rhs.darkThemeName = ""
        rhs.hasInitializedThemePreferences = false
        return lhs == rhs
    }

    /// Generates the Ghostty `TerminalConfiguration` overrides applied on top of base config.
    ///
    /// When `respectingUserConfig` is `true`, only keys explicitly modified by the user in Mewty
    /// (`customizedGhosttyKeys`) plus any non-empty `fontFamily` are emitted, allowing untouched
    /// settings to inherit cleanly from the user's native Ghostty config.
    public func makeGhosttyOverrides(respectingUserConfig: Bool = false) -> TerminalConfiguration {
        let shouldEmit: (String) -> Bool = { key in
            !respectingUserConfig || customizedGhosttyKeys.contains(key)
        }

        return TerminalConfiguration { builder in
            let trimmedFont = fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFont.isEmpty {
                // Reset any inherited Ghostty `font-family` list before appending Mewty's override
                // so Mewty's chosen family becomes primary rather than a fallback.
                builder.withCustom("font-family", "")
                builder.withFontFamily(trimmedFont)
            }
            if shouldEmit(GhosttyOverrideKey.fontSize) {
                builder.withFontSize(Float(min(max(fontSize, 9), 28)))
            }
            if shouldEmit(GhosttyOverrideKey.fontThicken) {
                builder.withFontThicken(fontThicken)
            }
            if shouldEmit(GhosttyOverrideKey.cursorStyle) {
                builder.withCursorStyle(cursorStyle.ghosttyStyle)
            }
            if shouldEmit(GhosttyOverrideKey.cursorBlink) {
                builder.withCursorStyleBlink(cursorBlink)
            }
            if shouldEmit(GhosttyOverrideKey.windowPaddingX) {
                builder.withWindowPaddingX(min(max(windowPaddingX, 0), 32))
            }
            if shouldEmit(GhosttyOverrideKey.windowPaddingY) {
                builder.withWindowPaddingY(min(max(windowPaddingY, 0), 32))
            }
            if shouldEmit(GhosttyOverrideKey.optionAsAlt) {
                builder.withCustom("macos-option-as-alt", optionAsAlt ? "true" : "false")
            }
            if shouldEmit(GhosttyOverrideKey.shellIntegration) {
                builder.withCustom("shell-integration", shellIntegration ? "detect" : "none")
            }
            if shouldEmit(GhosttyOverrideKey.scrollbackLimitMB) {
                builder.withCustom("scrollback-limit", "\(max(1, scrollbackLimitMB) * 1_000_000)")
            }
            if shouldEmit(GhosttyOverrideKey.copyOnSelect) {
                builder.withCustom("copy-on-select", copyOnSelect ? "clipboard" : "false")
            }
            if shouldEmit(GhosttyOverrideKey.pasteProtection) {
                builder.withCustom("clipboard-paste-protection", pasteProtection ? "true" : "false")
            }
        }
    }

    mutating func recordCustomizedGhosttyKeys(comparedTo previous: MewtySettingsValues) {
        if fontSize != previous.fontSize { customizedGhosttyKeys.insert(GhosttyOverrideKey.fontSize) }
        if fontThicken != previous.fontThicken { customizedGhosttyKeys.insert(GhosttyOverrideKey.fontThicken) }
        if cursorStyle != previous.cursorStyle { customizedGhosttyKeys.insert(GhosttyOverrideKey.cursorStyle) }
        if cursorBlink != previous.cursorBlink { customizedGhosttyKeys.insert(GhosttyOverrideKey.cursorBlink) }
        if windowPaddingX != previous.windowPaddingX { customizedGhosttyKeys.insert(GhosttyOverrideKey.windowPaddingX) }
        if windowPaddingY != previous.windowPaddingY { customizedGhosttyKeys.insert(GhosttyOverrideKey.windowPaddingY) }
        if optionAsAlt != previous.optionAsAlt { customizedGhosttyKeys.insert(GhosttyOverrideKey.optionAsAlt) }
        if shellIntegration != previous.shellIntegration { customizedGhosttyKeys.insert(GhosttyOverrideKey.shellIntegration) }
        if scrollbackLimitMB != previous.scrollbackLimitMB { customizedGhosttyKeys.insert(GhosttyOverrideKey.scrollbackLimitMB) }
        if copyOnSelect != previous.copyOnSelect { customizedGhosttyKeys.insert(GhosttyOverrideKey.copyOnSelect) }
        if pasteProtection != previous.pasteProtection { customizedGhosttyKeys.insert(GhosttyOverrideKey.pasteProtection) }
        if termValue != previous.termValue { customizedGhosttyKeys.insert(GhosttyOverrideKey.termValue) }
    }

    // MARK: - Reading a Settings File

    /// Reads a settings file. A setting that is missing or has an invalid value gets its default.
    ///
    /// - Throws: If `data` is not a JSON object.
    init(settingsFile data: Data) throws {
        guard let file = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        let defaults = MewtySettingsValues()
        var fallback = defaults
        // Files from before schema v2 do not say so.
        fallback.settingsSchemaVersion = 1
        fallback.hasInitializedThemePreferences = [
            "themeFollowsSystem", "selectedThemeName", "lightThemeName", "darkThemeName",
        ].contains { file[$0] != nil }

        self = try Self.merging(file.filter { !($0.value is NSNull) }, into: fallback)
        customizedGhosttyKeys.remove("fontFamily")
        // Ensure Ghostty keys externally edited away from defaults in settings.json take effect
        // even if the user did not manually maintain `customizedGhosttyKeys`.
        recordCustomizedGhosttyKeys(comparedTo: defaults)
    }

    private static func merging(_ file: [String: Any], into fallback: Self) throws -> Self {
        func decode(_ object: [String: Any]) throws -> Self {
            try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fallback)) as? [String: Any] ?? [:]
        if let values = try? decode(base.merging(file) { $1 }) {
            return values
        }

        // Something is invalid. Add one setting at a time to leave out only what cannot be read.
        var merged = base
        for (key, value) in file where base[key] != nil {
            var candidate = merged
            candidate[key] = value
            do {
                _ = try decode(candidate)
                merged = candidate
            } catch {
                settingsLogger.warning(
                    "Invalid value for settings key '\(key, privacy: .public)'; falling back to default: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        return try decode(merged)
    }
}

/// A set written in a stable order, so that saving the same settings again gives the same file.
@propertyWrapper
public struct SortedInFile: Codable, Equatable, Sendable {
    public var wrappedValue: Set<String>

    public init(wrappedValue: Set<String>) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        wrappedValue = try Set(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try wrappedValue.sorted().encode(to: encoder)
    }
}

// MARK: - Live Settings Store

/// Single source of truth for all Mewty settings across the 6 settings categories,
/// persisted atomically as human-readable JSON at `~/.config/mewty/settings.json`.
@MainActor
public final class MewtySettings {
    public static let shared = MewtySettings()

    public let configFileURL: URL
    public private(set) var values: MewtySettingsValues

    public init(configFileURL: URL? = nil) {
        let defaultURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/settings.json")
        self.configFileURL = configFileURL ?? defaultURL
        if let loaded = Self.load(from: self.configFileURL) {
            let (migrated, didMigrate) = Self.migrateIfNeeded(loaded)
            self.values = migrated
            if didMigrate {
                save()
            }
        } else {
            self.values = MewtySettingsValues()
        }
    }

    public func update(_ mutate: (inout MewtySettingsValues) -> Void) {
        var next = values
        mutate(&next)
        next.recordCustomizedGhosttyKeys(comparedTo: values)
        guard next != values else { return }
        values = next
        save()
        NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
    }

    public func resetToDefaults() {
        var next = MewtySettingsValues()
        next.hasInitializedThemePreferences = true
        values = next
        save()
        NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
    }

    public func reloadFromDisk() {
        if let loaded = Self.load(from: configFileURL) {
            let (migrated, didMigrate) = Self.migrateIfNeeded(loaded)
            if migrated != values {
                values = migrated
                if didMigrate {
                    save()
                }
                NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
            } else if didMigrate {
                save()
            }
        }
    }

    /// Upgrades legacy v1 settings files that still carry the old uncustomized close defaults
    /// (`confirmBeforeClosingActiveTabs == false && ignoreIdleAgentsOnClose == true`) to v2's
    /// safe agent-protection defaults once, while respecting any explicit user choices afterward.
    private static func migrateIfNeeded(_ raw: MewtySettingsValues) -> (values: MewtySettingsValues, didMigrate: Bool) {
        guard raw.settingsSchemaVersion < MewtySettingsValues.currentSchemaVersion else {
            return (raw, false)
        }
        var migrated = raw
        if !migrated.confirmBeforeClosingActiveTabs && migrated.ignoreIdleAgentsOnClose {
            migrated.confirmBeforeClosingActiveTabs = true
            migrated.ignoreIdleAgentsOnClose = false
        }
        migrated.settingsSchemaVersion = MewtySettingsValues.currentSchemaVersion
        return (migrated, true)
    }

    /// Writes the current settings JSON if the file does not yet exist on disk
    /// (so `Reveal in Finder` always works even before the first edit).
    public func ensureConfigFileExists() {
        if !FileManager.default.fileExists(atPath: configFileURL.path) {
            save()
        }
    }

    private func save() {
        let dir = configFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: dir.path
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(values)
            try data.write(to: configFileURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: configFileURL.path
            )
        } catch {
            settingsLogger.error(
                "Failed to save settings to \(self.configFileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private static func load(from url: URL) -> MewtySettingsValues? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try MewtySettingsValues(settingsFile: data)
        } catch {
            settingsLogger.error(
                "Failed to load settings from \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            backupCorruptSettingsFileIfNeeded(at: url)
            return nil
        }
    }

    /// Preserves a corrupt `settings.json` alongside a timestamped `.corrupt` backup before
    /// any subsequent defaults persistence can overwrite the file.
    private static func backupCorruptSettingsFileIfNeeded(at url: URL) {
        let timestamp = Int(Date().timeIntervalSince1970)
        let backupURL = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt.\(timestamp)")
        guard !FileManager.default.fileExists(atPath: backupURL.path) else { return }
        try? FileManager.default.copyItem(at: url, to: backupURL)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: backupURL.path
        )
    }
}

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
        case "view": return .workspace
        case "keyBindings": return .advanced
        default: return nil
        }
    }

    /// Search keywords matched by the Settings sidebar live search box.
    public var searchKeywords: [String] {
        switch self {
        case .general:
            ["general", "startup", "quit", "close", "closing", "confirm", "confirmation", "idle", "window", "application"]
        case .terminal:
            ["terminal", "shell", "zsh", "bash", "program", "custom", "start", "working directory", "cwd", "inherit", "prompt", "jump", "highlight", "seconds", "scrollback", "history", "unlimited"]
        case .appearance:
            ["appearance", "theme", "themes", "one dark", "ink mist", "color", "palette", "font", "typography", "preview", "size", "inherit", "ghostty", "cursor", "blink", "jetbrains", "monospace"]
        case .workspace:
            ["workspace", "view", "sidebar", "rail", "chrome", "details", "width", "tabs", "shortcut", "numbers", "title", "status", "indicator", "dot", "launch"]
        case .agents:
            ["agents", "workflow", "launch", "default", "claude", "pi", "agy", "antigravity", "integration", "integrations", "sleep", "awake", "background", "alerts", "notification", "notifications", "notify", "banner", "banners", "badge", "completed", "complete", "finished", "intervention", "sound", "dock", "bell", "tracking", "session", "transcript", "transcripts", "subagent", "kqueue", "discover", "config", "home", "directory", "sessions", "claude_config_dir", "cli", "ready", "basic", "missing"]
        case .advanced:
            ["advanced", "shortcuts", "key bindings", "hotkey", "keyboard", "cmd", "palette", "switcher", "inbox", "zoom", "clear", "fullscreen", "config", "ghostty", "reload", "json", "reset", "maintenance", "storage", "files", "reveal", "diagnostics"]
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

// MARK: - Serializable Settings Payload

/// Every setting, with its default. The property names are the keys in the settings file.
public struct MewtySettingsValues: Codable, Equatable, Sendable {
    public static let currentSchemaVersion: Int = 3

    // Valid numeric bounds (shared across load, update, UI, and conversions)
    public static let fontSizeRange: ClosedRange<Double> = 9 ... 28
    public static let defaultFallbackFontSize: Double = 13
    public static let unlimitedScrollbackLimitMB: Int = 0
    public static let scrollbackLimitMBRange: ClosedRange<Int> = 1 ... 50
    public static let defaultScrollbackLimitMB: Int = 5
    public static let defaultCursorBlink: Bool = false
    public static let sidebarWidthRange: ClosedRange<Double> = 168 ... 240
    public static let defaultSidebarWidth: Double = 188
    public static let detailsPanelWidthRange: ClosedRange<Double> = 200 ... 300
    public static let defaultDetailsPanelWidth: Double = 220
    public static let promptJumpHighlightSecondsRange: ClosedRange<Double> = 0.5 ... 10.0
    public static let defaultPromptJumpHighlightSeconds: Double = 2.2

    // Schema
    public var settingsSchemaVersion: Int = MewtySettingsValues.currentSchemaVersion

    // General
    public var quitWhenLastWindowClosed: Bool = true
    public var confirmBeforeClosingActiveTabs: Bool = true
    public var ignoreIdleAgentsOnClose: Bool = false

    // Terminal / Shell (only Mewty-owned startup & prompt jump + independent scrollback)
    public var customShellPath: String = ""
    public var workingDirectoryMode: WorkingDirectoryInheritance = .inheritActiveTab
    public var customWorkingDirectory: String = ""
    public var scrollbackLimitMB: Int = MewtySettingsValues.defaultScrollbackLimitMB
    public var promptJumpHighlightSeconds: Double = MewtySettingsValues.defaultPromptJumpHighlightSeconds

    // Agents
    public var defaultAgent: String = AgentKind.claude.rawValue
    public var preventSleepWhileProcessing: Bool = true
    public var notifyWhenWaitingInput: Bool = true
    public var notifyWhenCompleted: Bool = true
    public var notificationSoundEnabled: Bool = true
    public var showDockBadge: Bool = true
    public var autoDiscoverTranscriptPrompts: Bool = true
    public var claudeConfigDir: String = ""

    // View
    public var showSidebarOnLaunch: Bool = true
    public var showDetailsPanelOnLaunch: Bool = false
    public var sidebarWidth: Double = MewtySettingsValues.defaultSidebarWidth
    public var detailsPanelWidth: Double = MewtySettingsValues.defaultDetailsPanelWidth
    public var showTabShortcutNumbers: Bool = true
    public var allowProgramsToSetTitle: Bool = false

    // Appearance — Single Theme Choice (One Dark | Ink Mist)
    public var selectedThemeName: String = ThemeManager.defaultThemeName

    // Appearance — Four Ghostty-overlapping controls:
    // 1–2. Inheritable font family (empty = inherit) & font size (nil = inherit)
    // 3–4. Mewty-controlled cursor blink & scrollbackLimitMB (always emitted after user config)
    public var fontFamily: String = ""
    public var fontSize: Double? = nil
    public var cursorBlink: Bool = MewtySettingsValues.defaultCursorBlink

    public init() {}

    public var resolvedDefaultAgent: AgentKind {
        AgentKind(rawValue: defaultAgent) ?? AgentClassifier.parseAgentAlias(defaultAgent) ?? .claude
    }

    /// Validated explicit font size override, or `nil` when inheriting from Ghostty.
    public var clampedFontSize: Double? {
        guard let fontSize else { return nil }
        return Self.clampFontSize(fontSize)
    }

    /// Whether scrollback history is unlimited (`scrollbackLimitMB == 0`).
    public var isScrollbackUnlimited: Bool {
        clampedScrollbackLimitMB == Self.unlimitedScrollbackLimitMB
    }

    /// Validated scrollback ceiling in MB (`0` = unlimited; otherwise clamped to `1...50`).
    public var clampedScrollbackLimitMB: Int {
        Self.clampScrollbackLimitMB(scrollbackLimitMB)
    }

    /// Overflow-safe scrollback limit in bytes (`0` when unlimited; otherwise `clampedScrollbackLimitMB * 1_000_000`).
    public var scrollbackLimitBytes: Int {
        clampedScrollbackLimitMB * 1_000_000
    }

    /// Overflow-safe prompt jump highlight delay in nanoseconds.
    public var promptJumpHighlightNanoseconds: UInt64 {
        Self.promptJumpHighlightNanoseconds(for: promptJumpHighlightSeconds)
    }

    public static func clampFontSize(_ raw: Double) -> Double? {
        guard raw.isFinite else { return nil }
        return min(max(raw, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }

    public static func clampScrollbackLimitMB(_ raw: Int) -> Int {
        if raw == unlimitedScrollbackLimitMB {
            return unlimitedScrollbackLimitMB
        }
        return min(max(raw, scrollbackLimitMBRange.lowerBound), scrollbackLimitMBRange.upperBound)
    }

    public static func clampSidebarWidth(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultSidebarWidth }
        return min(max(raw, sidebarWidthRange.lowerBound), sidebarWidthRange.upperBound)
    }

    public static func clampDetailsPanelWidth(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultDetailsPanelWidth }
        return min(max(raw, detailsPanelWidthRange.lowerBound), detailsPanelWidthRange.upperBound)
    }

    public static func clampPromptJumpHighlightSeconds(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultPromptJumpHighlightSeconds }
        return min(max(raw, promptJumpHighlightSecondsRange.lowerBound), promptJumpHighlightSecondsRange.upperBound)
    }

    public static func promptJumpHighlightNanoseconds(for seconds: Double) -> UInt64 {
        let clamped = clampPromptJumpHighlightSeconds(seconds)
        return UInt64((clamped * 1_000_000_000).rounded())
    }

    public mutating func sanitizeNumericBounds() {
        fontSize = fontSize.flatMap(Self.clampFontSize)
        scrollbackLimitMB = Self.clampScrollbackLimitMB(scrollbackLimitMB)
        sidebarWidth = Self.clampSidebarWidth(sidebarWidth)
        detailsPanelWidth = Self.clampDetailsPanelWidth(detailsPanelWidth)
        promptJumpHighlightSeconds = Self.clampPromptJumpHighlightSeconds(promptJumpHighlightSeconds)
    }

    /// Returns `true` when every non-theme preference field matches `other`, allowing UI
    /// observers to avoid full section rebuilds when only the theme choice changed.
    public func matchesExcludingThemePreferences(_ other: MewtySettingsValues) -> Bool {
        var lhs = self
        var rhs = other
        lhs.selectedThemeName = ""
        rhs.selectedThemeName = ""
        return lhs == rhs
    }

    /// Generates the Ghostty `TerminalConfiguration` overrides applied after user Ghostty config
    /// and pre-expanded `config-file` includes:
    /// - `font-family` and `font-size` are emitted ONLY when explicitly set in Mewty (otherwise inherited).
    /// - `cursor-style-blink` and `scrollback-limit` are ALWAYS explicitly controlled by Mewty.
    public func makeGhosttyOverrides() -> TerminalConfiguration {
        TerminalConfiguration { builder in
            let trimmedFont = fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFont.isEmpty {
                // Reset any inherited Ghostty `font-family` list before appending Mewty's override
                // so Mewty's chosen family becomes primary rather than a fallback.
                builder.withCustom("font-family", "")
                builder.withFontFamily(trimmedFont)
            }
            if let explicitSize = clampedFontSize {
                builder.withFontSize(Float(explicitSize))
            }
            builder.withCursorStyleBlink(cursorBlink)
            if isScrollbackUnlimited {
                builder.withCustom("scrollback-limit-bytes", "unlimited")
                builder.withCustom("scrollback-limit-lines", "unlimited")
            } else {
                builder.withCustom("scrollback-limit", "\(scrollbackLimitBytes)")
            }
        }
    }

    /// Produces updated settings with normalized numeric bounds.
    func changed(by mutate: (inout MewtySettingsValues) -> Void) -> MewtySettingsValues {
        var next = self
        mutate(&next)
        next.sanitizeNumericBounds()
        return next
    }

    // MARK: - Reading a Settings File

    /// Reads a settings file. A setting that is missing or has an invalid value gets its default.
    /// Legacy v1/v2 `customizedGhosttyKeys` is consulted strictly to distinguish a user who
    /// manually chose `fontSize == 13` from an untouched legacy default `13` (which now inherits).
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

        // Detect legacy schema files (`< 3` or carrying legacy `customizedGhosttyKeys`).
        let rawVersion = (file["settingsSchemaVersion"] as? NSNumber).flatMap {
            CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue
        } ?? 1
        let legacyCustomizedKeys = Set((file["customizedGhosttyKeys"] as? [String]) ?? [])
        let isLegacyFontSizeSchema = rawVersion < 3 || file["customizedGhosttyKeys"] != nil

        var filtered = file.filter { !($0.value is NSNull) }
        // Legacy theme slot migration: when a legacy file used Auto Light/Dark (`themeFollowsSystem == true`),
        // carry over an explicit One Dark / Ink Mist dark slot choice into `selectedThemeName` without
        // rewriting the user's legacy file on disk.
        let legacyFollowsSystem = (filtered["themeFollowsSystem"] as? NSNumber).flatMap {
            CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
        } ?? false
        if legacyFollowsSystem,
           let legacyDarkSlot = filtered["darkThemeName"] as? String,
           let matched = ThemeManager.findTheme(named: legacyDarkSlot, in: ThemeManager.builtInThemes)
        {
            filtered["selectedThemeName"] = matched.name
        }

        if isLegacyFontSizeSchema, let rawFontSize = filtered["fontSize"] as? NSNumber,
           CFGetTypeID(rawFontSize) != CFBooleanGetTypeID()
        {
            let value = rawFontSize.doubleValue
            if value == Self.defaultFallbackFontSize && !legacyCustomizedKeys.contains("fontSize") {
                // Legacy untouched default 13 -> inherit from Ghostty.
                filtered.removeValue(forKey: "fontSize")
            }
        }

        self = try Self.merging(filtered, into: fallback)
        sanitizeNumericBounds()
    }

    private static func merging(_ file: [String: Any], into fallback: Self) throws -> Self {
        func decode(_ object: [String: Any]) throws -> Self {
            try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fallback)) as? [String: Any] ?? [:]
        // Include optional keys that JSONEncoder omits when nil in `fallback` (e.g. `fontSize`).
        let knownOptionalKeys: Set<String> = ["fontSize"]
        let allowedKeys = Set(base.keys).union(knownOptionalKeys)
        let relevant = file.filter { allowedKeys.contains($0.key) }

        if let values = try? decode(base.merging(relevant) { $1 }) {
            return values
        }

        // Something is invalid. Add one setting at a time to leave out only what cannot be read.
        var merged = base
        for (key, value) in relevant {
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

// MARK: - Settings File Errors

public enum SettingsFileError: Equatable, Sendable {
    public enum LoadSource: Equatable, Sendable {
        case startup
        case reload
    }

    case loadFailed(source: LoadSource, fileURL: URL, backupURL: URL?, reason: String)
    case saveFailed(fileURL: URL, reason: String)

    public var alertTitle: String {
        switch self {
        case .loadFailed(source: .startup, _, _, _):
            "Could Not Load Settings"
        case .loadFailed(source: .reload, _, _, _):
            "Could Not Reload Settings"
        case .saveFailed:
            "Could Not Save Settings"
        }
    }

    public var alertMessage: String {
        switch self {
        case let .loadFailed(source, fileURL, backupURL, reason):
            let filePath = PathUtils.abbreviateHome(fileURL.path)
            let activeSettingsNote = switch source {
            case .startup:
                "Default settings are currently in use."
            case .reload:
                "Your previous settings remain in use."
            }
            let backupNote = if let backupURL {
                "The next change made in Settings will overwrite this file. A backup was saved to \(PathUtils.abbreviateHome(backupURL.path))."
            } else {
                "The next change made in Settings will overwrite this file. A backup could not be saved."
            }
            return "Mewty could not read \(filePath), so the file was not applied (\(reason)). \(activeSettingsNote)\n\n\(backupNote)"

        case let .saveFailed(fileURL, reason):
            let filePath = PathUtils.abbreviateHome(fileURL.path)
            return "Mewty could not save changes to \(filePath) (\(reason)). Your changes remain active for this session, but may not be preserved after quitting."
        }
    }
}

// MARK: - Live Settings Store

/// Single source of truth for all Mewty settings across the 6 settings categories,
/// persisted atomically as human-readable JSON at `~/.config/mewty/settings.json`.
@MainActor
public final class MewtySettings {
    private enum LoadOutcome {
        case missing
        case loaded(MewtySettingsValues)
        case failed(SettingsFileError)
    }

    public static let shared = MewtySettings()

    public let configFileURL: URL
    public private(set) var values: MewtySettingsValues
    /// Non-nil when the most recent load attempt failed; cleared on a successful reload or save.
    public private(set) var lastLoadError: SettingsFileError?
    /// Non-nil when the most recent save attempt failed; cleared on the next successful save.
    public private(set) var lastSaveError: String?
    /// Called when loading or saving `settings.json` fails. Consecutive save failures fire only once
    /// until a save succeeds. Startup load happens before this callback can be set; inspect `lastLoadError`.
    public var onFileError: ((SettingsFileError) -> Void)?

    private var hasReportedSaveError = false

    public init(configFileURL: URL? = nil) {
        let defaultURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/settings.json")
        self.configFileURL = configFileURL ?? defaultURL
        switch Self.load(from: self.configFileURL, source: .startup) {
        case .missing:
            self.values = MewtySettingsValues()
            self.lastLoadError = nil
        case let .loaded(loaded):
            self.values = Self.migrated(loaded)
            self.lastLoadError = nil
        case let .failed(error):
            self.values = MewtySettingsValues()
            self.lastLoadError = error
        }
    }

    @discardableResult
    public func update(_ mutate: (inout MewtySettingsValues) -> Void) -> Bool {
        replaceValues(with: values.changed(by: mutate))
    }

    /// Stores what `MewtySettingsValues.changed(by:)` returned.
    @discardableResult
    func replaceValues(with next: MewtySettingsValues) -> Bool {
        var sanitized = next
        sanitized.sanitizeNumericBounds()
        sanitized.settingsSchemaVersion = MewtySettingsValues.currentSchemaVersion
        guard sanitized != values else { return lastSaveError == nil }
        values = sanitized
        let saved = save()
        NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
        return saved
    }

    @discardableResult
    public func resetToDefaults() -> Bool {
        let next = MewtySettingsValues()
        values = next
        let saved = save()
        NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
        return saved
    }

    public func reloadFromDisk() {
        switch Self.load(from: configFileURL, source: .reload) {
        case .missing:
            lastLoadError = nil
        case let .loaded(loaded):
            lastLoadError = nil
            let migrated = Self.migrated(loaded)
            if migrated != values {
                values = migrated
                NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
            }
        case let .failed(error):
            lastLoadError = error
            onFileError?(error)
        }
    }

    /// Upgrades legacy v1 settings files that still carry the old uncustomized close defaults
    /// (`confirmBeforeClosingActiveTabs == false && ignoreIdleAgentsOnClose == true`) to safe
    /// agent-protection defaults. The file itself is only written with the next change.
    private static func migrated(_ raw: MewtySettingsValues) -> MewtySettingsValues {
        guard raw.settingsSchemaVersion < 2 else { return raw }
        var migrated = raw
        if !migrated.confirmBeforeClosingActiveTabs && migrated.ignoreIdleAgentsOnClose {
            migrated.confirmBeforeClosingActiveTabs = true
            migrated.ignoreIdleAgentsOnClose = false
        }
        migrated.settingsSchemaVersion = MewtySettingsValues.currentSchemaVersion
        return migrated
    }

    /// Writes the current settings JSON if the file does not yet exist on disk
    /// (so `Reveal in Finder` always works even before the first edit).
    @discardableResult
    public func ensureConfigFileExists() -> Bool {
        if !FileManager.default.fileExists(atPath: configFileURL.path) {
            return save()
        }
        return true
    }

    @discardableResult
    private func save() -> Bool {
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
            lastLoadError = nil
            lastSaveError = nil
            hasReportedSaveError = false
            return true
        } catch {
            lastSaveError = error.localizedDescription
            settingsLogger.error(
                "Failed to save settings to \(self.configFileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            if !hasReportedSaveError, let onFileError {
                hasReportedSaveError = true
                onFileError(.saveFailed(fileURL: configFileURL, reason: error.localizedDescription))
            }
            return false
        }
    }

    private static func load(from url: URL, source: SettingsFileError.LoadSource) -> LoadOutcome {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let data = try Data(contentsOf: url)
            return .loaded(try MewtySettingsValues(settingsFile: data))
        } catch {
            settingsLogger.error(
                "Failed to load settings from \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            let backupURL = backupCorruptSettingsFileIfNeeded(at: url)
            return .failed(.loadFailed(
                source: source,
                fileURL: url,
                backupURL: backupURL,
                reason: error.localizedDescription
            ))
        }
    }

    /// Preserves a corrupt `settings.json` alongside a timestamped `.corrupt` backup before
    /// any subsequent defaults persistence can overwrite the file.
    private static func backupCorruptSettingsFileIfNeeded(at url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return nil }
        let timestamp = Int(Date().timeIntervalSince1970)
        let backupURL = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt.\(timestamp)")
        if FileManager.default.fileExists(atPath: backupURL.path) {
            return backupURL
        }
        do {
            try FileManager.default.copyItem(at: url, to: backupURL)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: backupURL.path
            )
            return backupURL
        } catch {
            return nil
        }
    }
}

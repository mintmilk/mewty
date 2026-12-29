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
    case shell
    case controls
    case editor
    case agents
    case view
    case appearance
    case recipes
    case keyBindings
    case advanced

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .shell: "Shell"
        case .controls: "Controls"
        case .editor: "Editor"
        case .agents: "Agents"
        case .view: "View"
        case .appearance: "Appearance"
        case .recipes: "Recipes"
        case .keyBindings: "Key Bindings"
        case .advanced: "Advanced"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "hexagon"
        case .shell: "terminal"
        case .controls: "cursorarrow"
        case .editor: "doc.text"
        case .agents: "cpu"
        case .view: "square.grid.2x2"
        case .appearance: "paintpalette"
        case .recipes: "book"
        case .keyBindings: "keyboard"
        case .advanced: "wrench.and.screwdriver"
        }
    }

    /// Search keywords matched by the Settings sidebar live search box.
    public var searchKeywords: [String] {
        switch self {
        case .general:
            ["general", "startup", "quit", "close", "closing", "confirm", "confirmation", "idle", "window", "application"]
        case .shell:
            ["shell", "zsh", "bash", "program", "custom", "start", "working directory", "cwd", "inherit", "term", "integration", "osc", "prompt", "option", "alt", "scrollback"]
        case .controls:
            ["controls", "autocomplete", "suggestions", "accept", "tab", "candidate", "panel", "escape", "inline", "ghost", "pinyin", "romaji", "typo", "path", "word", "learning", "secrets", "database", "completion", "clipboard", "copy", "select", "paste", "protection", "mouse"]
        case .editor:
            ["editor", "preferred", "vscode", "cursor", "zed", "windsurf", "xcode", "click", "file", "finder", "highlight", "prompt", "jump", "info", "seconds"]
        case .agents:
            ["agents", "workflow", "launch", "default", "claude", "codex", "pi", "agy", "hooks", "realtime", "integration", "integrations", "sleep", "awake", "background", "alerts", "notification", "notifications", "notify", "banner", "banners", "badge", "completed", "complete", "finished", "intervention", "sound", "dock", "bell", "tracking", "session", "transcript", "transcripts", "subagent", "kqueue", "discover", "config", "home", "directory", "sessions", "claude_config_dir", "codex_home", "cli", "ready", "basic", "missing"]
        case .view:
            ["view", "sidebar", "rail", "chrome", "details", "width", "tabs", "shortcut", "numbers", "title", "status", "indicator", "dot", "glow", "minimal", "accent", "bar", "launch"]
        case .appearance:
            ["appearance", "theme", "themes", "color", "swatch", "palette", "light", "dark", "separated", "system", "mode", "font", "typography", "preview", "size", "cursor", "blink", "spacing", "padding", "opacity", "glass", "transparent", "thicken"]
        case .recipes:
            ["recipes", "workspace", "snapshot", "workflow", "starter", "quick", "tabs", "launch", "save", "delete"]
        case .keyBindings:
            ["key bindings", "shortcuts", "hotkey", "keyboard", "cmd", "tab", "escape", "palette", "switcher", "inbox", "zoom", "clear", "reload", "fullscreen"]
        case .advanced:
            ["advanced", "config", "ghostty", "reload", "json", "socket", "reset", "clear", "maintenance", "storage", "files", "reveal", "themes", "diagnostics"]
        }
    }
}

// MARK: - Option Enums

public enum AcceptSuggestionKey: String, CaseIterable, Codable, Sendable {
    case tab
    case rightArrow
    case tabOrRightArrow

    public var displayTitle: String {
        switch self {
        case .tab: "Tab"
        case .rightArrow: "Right Arrow"
        case .tabOrRightArrow: "Tab or Right Arrow"
        }
    }
}

public enum CandidatePanelTrigger: String, CaseIterable, Codable, Sendable {
    case escapeKey
    case tabKey
    case auto
    case off

    public var displayTitle: String {
        switch self {
        case .escapeKey: "Escape Key"
        case .tabKey: "Tab"
        case .auto: "Auto"
        case .off: "Off"
        }
    }
}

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

public struct MewtySettingsValues: Codable, Equatable, Sendable {
    public static let opacityRange: ClosedRange<Int> = 60 ... 100
    public static let currentSchemaVersion: Int = 2

    public enum GhosttyOverrideKey {
        public static let fontFamily = "fontFamily"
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

    // Controls — Autocomplete
    public var acceptSuggestionKey: AcceptSuggestionKey = .tab
    public var candidatePanelTrigger: CandidatePanelTrigger = .escapeKey
    public var inlineSuggestionEnabled: Bool = true
    public var tabToResolvePaths: Bool = false
    public var onDeviceLearningEnabled: Bool = true
    public var skipSecretsEnabled: Bool = true
    // Controls — Input & Clipboard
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
    public var backgroundOpacityPercent: Int = 100
    public var customizedGhosttyKeys: Set<String> = []

    public init() {}

    public var clampedBackgroundOpacityPercent: Int {
        min(max(backgroundOpacityPercent, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
    }

    public var defaultAgentKind: AgentKind {
        get {
            AgentKind(rawValue: defaultAgent) ?? AgentClassifier.parseAgentAlias(defaultAgent) ?? .claude
        }
        set {
            defaultAgent = newValue.rawValue
        }
    }

    public var resolvedDefaultAgent: AgentKind {
        defaultAgentKind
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
        if fontFamily != previous.fontFamily { customizedGhosttyKeys.insert(GhosttyOverrideKey.fontFamily) }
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
    }

    // MARK: - Resilient Codable

    private enum CodingKeys: String, CodingKey {
        case settingsSchemaVersion
        case quitWhenLastWindowClosed
        case confirmBeforeClosingActiveTabs
        case ignoreIdleAgentsOnClose
        case externalEditor
        case customShellPath
        case workingDirectoryMode
        case customWorkingDirectory
        case termValue
        case shellIntegration
        case optionAsAlt
        case scrollbackLimitMB
        case acceptSuggestionKey
        case candidatePanelTrigger
        case inlineSuggestionEnabled
        case tabToResolvePaths
        case onDeviceLearningEnabled
        case skipSecretsEnabled
        case copyOnSelect
        case pasteProtection
        case clickFileBehavior
        case promptJumpHighlightSeconds
        case defaultAgent
        case preventSleepWhileProcessing
        case notifyWhenWaitingInput
        case notifyWhenCompleted
        case notificationSoundEnabled
        case showDockBadge
        case autoDiscoverTranscriptPrompts
        case claudeConfigDir
        case codexHomeDir
        case showSidebarOnLaunch
        case showDetailsPanelOnLaunch
        case sidebarWidth
        case detailsPanelWidth
        case showTabShortcutNumbers
        case allowProgramsToSetTitle
        case statusIndicatorStyle
        case themeFollowsSystem
        case selectedThemeName
        case lightThemeName
        case darkThemeName
        case hasInitializedThemePreferences
        case fontFamily
        case fontSize
        case fontThicken
        case cursorStyle
        case cursorBlink
        case windowPaddingX
        case windowPaddingY
        case backgroundOpacityPercent
        case customizedGhosttyKeys
    }

    private static func decodeField<T: Decodable>(
        _ type: T.Type,
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        default defaultValue: T
    ) -> T {
        do {
            return try container.decodeIfPresent(type, forKey: key) ?? defaultValue
        } catch {
            settingsLogger.warning(
                "Invalid value for settings key '\(key.stringValue, privacy: .public)'; falling back to default: \(error.localizedDescription, privacy: .public)"
            )
            return defaultValue
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = MewtySettingsValues()

        // Legacy settings files created prior to schema v2 omitted `settingsSchemaVersion`.
        settingsSchemaVersion = Self.decodeField(Int.self, from: container, forKey: .settingsSchemaVersion, default: 1)
        quitWhenLastWindowClosed = Self.decodeField(Bool.self, from: container, forKey: .quitWhenLastWindowClosed, default: defaults.quitWhenLastWindowClosed)
        confirmBeforeClosingActiveTabs = Self.decodeField(Bool.self, from: container, forKey: .confirmBeforeClosingActiveTabs, default: defaults.confirmBeforeClosingActiveTabs)
        ignoreIdleAgentsOnClose = Self.decodeField(Bool.self, from: container, forKey: .ignoreIdleAgentsOnClose, default: defaults.ignoreIdleAgentsOnClose)
        externalEditor = Self.decodeField(ExternalEditorApp.self, from: container, forKey: .externalEditor, default: defaults.externalEditor)

        customShellPath = Self.decodeField(String.self, from: container, forKey: .customShellPath, default: defaults.customShellPath)
        workingDirectoryMode = Self.decodeField(WorkingDirectoryInheritance.self, from: container, forKey: .workingDirectoryMode, default: defaults.workingDirectoryMode)
        customWorkingDirectory = Self.decodeField(String.self, from: container, forKey: .customWorkingDirectory, default: defaults.customWorkingDirectory)
        termValue = Self.decodeField(String.self, from: container, forKey: .termValue, default: defaults.termValue)
        shellIntegration = Self.decodeField(Bool.self, from: container, forKey: .shellIntegration, default: defaults.shellIntegration)
        optionAsAlt = Self.decodeField(Bool.self, from: container, forKey: .optionAsAlt, default: defaults.optionAsAlt)
        scrollbackLimitMB = Self.decodeField(Int.self, from: container, forKey: .scrollbackLimitMB, default: defaults.scrollbackLimitMB)

        acceptSuggestionKey = Self.decodeField(AcceptSuggestionKey.self, from: container, forKey: .acceptSuggestionKey, default: defaults.acceptSuggestionKey)
        candidatePanelTrigger = Self.decodeField(CandidatePanelTrigger.self, from: container, forKey: .candidatePanelTrigger, default: defaults.candidatePanelTrigger)
        inlineSuggestionEnabled = Self.decodeField(Bool.self, from: container, forKey: .inlineSuggestionEnabled, default: defaults.inlineSuggestionEnabled)
        tabToResolvePaths = Self.decodeField(Bool.self, from: container, forKey: .tabToResolvePaths, default: defaults.tabToResolvePaths)
        onDeviceLearningEnabled = Self.decodeField(Bool.self, from: container, forKey: .onDeviceLearningEnabled, default: defaults.onDeviceLearningEnabled)
        skipSecretsEnabled = Self.decodeField(Bool.self, from: container, forKey: .skipSecretsEnabled, default: defaults.skipSecretsEnabled)
        copyOnSelect = Self.decodeField(Bool.self, from: container, forKey: .copyOnSelect, default: defaults.copyOnSelect)
        pasteProtection = Self.decodeField(Bool.self, from: container, forKey: .pasteProtection, default: defaults.pasteProtection)

        clickFileBehavior = Self.decodeField(FileClickBehavior.self, from: container, forKey: .clickFileBehavior, default: defaults.clickFileBehavior)
        promptJumpHighlightSeconds = Self.decodeField(Double.self, from: container, forKey: .promptJumpHighlightSeconds, default: defaults.promptJumpHighlightSeconds)

        defaultAgent = Self.decodeField(String.self, from: container, forKey: .defaultAgent, default: defaults.defaultAgent)
        preventSleepWhileProcessing = Self.decodeField(Bool.self, from: container, forKey: .preventSleepWhileProcessing, default: defaults.preventSleepWhileProcessing)
        notifyWhenWaitingInput = Self.decodeField(Bool.self, from: container, forKey: .notifyWhenWaitingInput, default: defaults.notifyWhenWaitingInput)
        notifyWhenCompleted = Self.decodeField(Bool.self, from: container, forKey: .notifyWhenCompleted, default: defaults.notifyWhenCompleted)
        notificationSoundEnabled = Self.decodeField(Bool.self, from: container, forKey: .notificationSoundEnabled, default: defaults.notificationSoundEnabled)
        showDockBadge = Self.decodeField(Bool.self, from: container, forKey: .showDockBadge, default: defaults.showDockBadge)
        autoDiscoverTranscriptPrompts = Self.decodeField(Bool.self, from: container, forKey: .autoDiscoverTranscriptPrompts, default: defaults.autoDiscoverTranscriptPrompts)
        claudeConfigDir = Self.decodeField(String.self, from: container, forKey: .claudeConfigDir, default: defaults.claudeConfigDir)
        codexHomeDir = Self.decodeField(String.self, from: container, forKey: .codexHomeDir, default: defaults.codexHomeDir)

        showSidebarOnLaunch = Self.decodeField(Bool.self, from: container, forKey: .showSidebarOnLaunch, default: defaults.showSidebarOnLaunch)
        showDetailsPanelOnLaunch = Self.decodeField(Bool.self, from: container, forKey: .showDetailsPanelOnLaunch, default: defaults.showDetailsPanelOnLaunch)
        sidebarWidth = Self.decodeField(Double.self, from: container, forKey: .sidebarWidth, default: defaults.sidebarWidth)
        detailsPanelWidth = Self.decodeField(Double.self, from: container, forKey: .detailsPanelWidth, default: defaults.detailsPanelWidth)
        showTabShortcutNumbers = Self.decodeField(Bool.self, from: container, forKey: .showTabShortcutNumbers, default: defaults.showTabShortcutNumbers)
        allowProgramsToSetTitle = Self.decodeField(Bool.self, from: container, forKey: .allowProgramsToSetTitle, default: defaults.allowProgramsToSetTitle)
        statusIndicatorStyle = Self.decodeField(TabStatusIndicatorStyle.self, from: container, forKey: .statusIndicatorStyle, default: defaults.statusIndicatorStyle)

        themeFollowsSystem = Self.decodeField(Bool.self, from: container, forKey: .themeFollowsSystem, default: defaults.themeFollowsSystem)
        selectedThemeName = Self.decodeField(String.self, from: container, forKey: .selectedThemeName, default: defaults.selectedThemeName)
        lightThemeName = Self.decodeField(String.self, from: container, forKey: .lightThemeName, default: defaults.lightThemeName)
        darkThemeName = Self.decodeField(String.self, from: container, forKey: .darkThemeName, default: defaults.darkThemeName)
        let explicitThemeFieldPresent = container.contains(.themeFollowsSystem)
            || container.contains(.selectedThemeName)
            || container.contains(.lightThemeName)
            || container.contains(.darkThemeName)
        hasInitializedThemePreferences = Self.decodeField(
            Bool.self,
            from: container,
            forKey: .hasInitializedThemePreferences,
            default: explicitThemeFieldPresent
        )

        fontFamily = Self.decodeField(String.self, from: container, forKey: .fontFamily, default: defaults.fontFamily)
        fontSize = Self.decodeField(Double.self, from: container, forKey: .fontSize, default: defaults.fontSize)
        fontThicken = Self.decodeField(Bool.self, from: container, forKey: .fontThicken, default: defaults.fontThicken)
        cursorStyle = Self.decodeField(MewtyCursorStyle.self, from: container, forKey: .cursorStyle, default: defaults.cursorStyle)
        cursorBlink = Self.decodeField(Bool.self, from: container, forKey: .cursorBlink, default: defaults.cursorBlink)
        windowPaddingX = Self.decodeField(Int.self, from: container, forKey: .windowPaddingX, default: defaults.windowPaddingX)
        windowPaddingY = Self.decodeField(Int.self, from: container, forKey: .windowPaddingY, default: defaults.windowPaddingY)
        backgroundOpacityPercent = Self.decodeField(Int.self, from: container, forKey: .backgroundOpacityPercent, default: defaults.backgroundOpacityPercent)
        customizedGhosttyKeys = Self.decodeField(Set<String>.self, from: container, forKey: .customizedGhosttyKeys, default: defaults.customizedGhosttyKeys)
        // Ensure Ghostty keys externally edited away from defaults in settings.json take effect
        // even if the user did not manually maintain `customizedGhosttyKeys`.
        recordCustomizedGhosttyKeys(comparedTo: defaults)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(settingsSchemaVersion, forKey: .settingsSchemaVersion)
        try container.encode(quitWhenLastWindowClosed, forKey: .quitWhenLastWindowClosed)
        try container.encode(confirmBeforeClosingActiveTabs, forKey: .confirmBeforeClosingActiveTabs)
        try container.encode(ignoreIdleAgentsOnClose, forKey: .ignoreIdleAgentsOnClose)
        try container.encode(externalEditor, forKey: .externalEditor)

        try container.encode(customShellPath, forKey: .customShellPath)
        try container.encode(workingDirectoryMode, forKey: .workingDirectoryMode)
        try container.encode(customWorkingDirectory, forKey: .customWorkingDirectory)
        try container.encode(termValue, forKey: .termValue)
        try container.encode(shellIntegration, forKey: .shellIntegration)
        try container.encode(optionAsAlt, forKey: .optionAsAlt)
        try container.encode(scrollbackLimitMB, forKey: .scrollbackLimitMB)

        try container.encode(acceptSuggestionKey, forKey: .acceptSuggestionKey)
        try container.encode(candidatePanelTrigger, forKey: .candidatePanelTrigger)
        try container.encode(inlineSuggestionEnabled, forKey: .inlineSuggestionEnabled)
        try container.encode(tabToResolvePaths, forKey: .tabToResolvePaths)
        try container.encode(onDeviceLearningEnabled, forKey: .onDeviceLearningEnabled)
        try container.encode(skipSecretsEnabled, forKey: .skipSecretsEnabled)
        try container.encode(copyOnSelect, forKey: .copyOnSelect)
        try container.encode(pasteProtection, forKey: .pasteProtection)

        try container.encode(clickFileBehavior, forKey: .clickFileBehavior)
        try container.encode(promptJumpHighlightSeconds, forKey: .promptJumpHighlightSeconds)

        try container.encode(defaultAgent, forKey: .defaultAgent)
        try container.encode(preventSleepWhileProcessing, forKey: .preventSleepWhileProcessing)
        try container.encode(notifyWhenWaitingInput, forKey: .notifyWhenWaitingInput)
        try container.encode(notifyWhenCompleted, forKey: .notifyWhenCompleted)
        try container.encode(notificationSoundEnabled, forKey: .notificationSoundEnabled)
        try container.encode(showDockBadge, forKey: .showDockBadge)
        try container.encode(autoDiscoverTranscriptPrompts, forKey: .autoDiscoverTranscriptPrompts)
        try container.encode(claudeConfigDir, forKey: .claudeConfigDir)
        try container.encode(codexHomeDir, forKey: .codexHomeDir)

        try container.encode(showSidebarOnLaunch, forKey: .showSidebarOnLaunch)
        try container.encode(showDetailsPanelOnLaunch, forKey: .showDetailsPanelOnLaunch)
        try container.encode(sidebarWidth, forKey: .sidebarWidth)
        try container.encode(detailsPanelWidth, forKey: .detailsPanelWidth)
        try container.encode(showTabShortcutNumbers, forKey: .showTabShortcutNumbers)
        try container.encode(allowProgramsToSetTitle, forKey: .allowProgramsToSetTitle)
        try container.encode(statusIndicatorStyle, forKey: .statusIndicatorStyle)

        try container.encode(themeFollowsSystem, forKey: .themeFollowsSystem)
        try container.encode(selectedThemeName, forKey: .selectedThemeName)
        try container.encode(lightThemeName, forKey: .lightThemeName)
        try container.encode(darkThemeName, forKey: .darkThemeName)
        try container.encode(hasInitializedThemePreferences, forKey: .hasInitializedThemePreferences)

        try container.encode(fontFamily, forKey: .fontFamily)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(fontThicken, forKey: .fontThicken)
        try container.encode(cursorStyle, forKey: .cursorStyle)
        try container.encode(cursorBlink, forKey: .cursorBlink)
        try container.encode(windowPaddingX, forKey: .windowPaddingX)
        try container.encode(windowPaddingY, forKey: .windowPaddingY)
        try container.encode(backgroundOpacityPercent, forKey: .backgroundOpacityPercent)
        // Encode sorted for deterministic JSON diffs.
        try container.encode(customizedGhosttyKeys.sorted(), forKey: .customizedGhosttyKeys)
    }
}

// MARK: - Live Settings Store

/// Single source of truth for all Mewty settings across the 10 settings categories,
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
        values = MewtySettingsValues()
        save()
        NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
    }

    public func reloadFromDisk() {
        if let loaded = Self.load(from: configFileURL) {
            var (migrated, didMigrate) = Self.migrateIfNeeded(loaded)
            let previousCustomized = migrated.customizedGhosttyKeys
            migrated.recordCustomizedGhosttyKeys(comparedTo: values)
            migrated.recordCustomizedGhosttyKeys(comparedTo: MewtySettingsValues())
            let updatedCustomKeys = migrated.customizedGhosttyKeys != previousCustomized

            if migrated != values {
                values = migrated
                if didMigrate || updatedCustomKeys {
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
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(values)
            try data.write(to: configFileURL, options: .atomic)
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
            return try JSONDecoder().decode(MewtySettingsValues.self, from: data)
        } catch {
            settingsLogger.error(
                "Failed to load settings from \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }
}

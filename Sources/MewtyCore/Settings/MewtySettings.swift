import AppKit
import Foundation
import GhosttyTerminal

public extension Notification.Name {
    static let mewtySettingsDidChange = Notification.Name("dev.mewty.settingsDidChange")
}

// MARK: - Settings Navigation Sections (Matching Otty Settings Sidebar)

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
            ["general", "startup", "quit", "close", "confirm", "idle", "editor", "integration", "window"]
        case .shell:
            ["shell", "zsh", "bash", "working directory", "cwd", "inherit", "term", "option", "alt", "scrollback"]
        case .controls:
            ["controls", "autocomplete", "suggestions", "accept", "tab", "candidate", "panel", "escape", "inline", "ghost", "pinyin", "romaji", "path", "learning", "secrets", "database", "copy", "paste", "mouse"]
        case .editor:
            ["editor", "vscode", "cursor", "zed", "xcode", "click", "file", "finder", "highlight", "prompt"]
        case .agents:
            ["agents", "claude", "codex", "pi", "agy", "hooks", "sleep", "notification", "transcript", "config"]
        case .view:
            ["view", "sidebar", "details", "width", "tabs", "shortcut", "numbers", "title", "status", "indicator", "dot"]
        case .appearance:
            ["appearance", "theme", "themes", "color", "swatch", "palette", "light", "dark", "font", "size", "cursor", "blink", "padding", "opacity", "thicken"]
        case .recipes:
            ["recipes", "workspace", "snapshot", "workflow", "tabs", "launch", "save"]
        case .keyBindings:
            ["key bindings", "shortcuts", "hotkey", "keyboard", "cmd", "tab", "escape"]
        case .advanced:
            ["advanced", "config", "json", "socket", "reset", "otty", "diagnostics"]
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

    public func open(path: String) {
        let url = URL(fileURLWithPath: path)
        if let bundleID = bundleIdentifier,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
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
    // General
    public var quitWhenLastWindowClosed: Bool = true
    public var confirmBeforeClosingActiveTabs: Bool = false
    public var ignoreIdleAgentsOnClose: Bool = true
    public var externalEditor: ExternalEditorApp = .vsCode

    // Shell
    public var customShellPath: String = ""
    public var workingDirectoryMode: WorkingDirectoryInheritance = .inheritActiveTab
    public var customWorkingDirectory: String = ""
    public var termValue: String = "xterm-ghostty"
    public var shellIntegration: Bool = true
    public var optionAsAlt: Bool = true
    public var scrollbackLimitMB: Int = 5

    // Controls — Autocomplete (matching Otty screenshot)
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

    // Appearance (Themes live in ThemeManager; Typography/Cursor/Spacing live here)
    public var fontFamily: String = ""
    public var fontSize: Double = 13
    public var fontThicken: Bool = false
    public var cursorStyle: MewtyCursorStyle = .block
    public var cursorBlink: Bool = false
    public var windowPaddingX: Int = 10
    public var windowPaddingY: Int = 8
    public var backgroundOpacityPercent: Int = 100

    public init() {}

    public var resolvedDefaultAgent: AgentKind {
        AgentKind(rawValue: defaultAgent) ?? .claude
    }

    /// Generates the Ghostty `TerminalConfiguration` overrides applied on top of base config.
    public func makeGhosttyOverrides() -> TerminalConfiguration {
        TerminalConfiguration { builder in
            let trimmedFont = fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFont.isEmpty {
                builder.withFontFamily(trimmedFont)
            }
            builder.withFontSize(Float(min(max(fontSize, 9), 28)))
            builder.withFontThicken(fontThicken)
            builder.withCursorStyle(cursorStyle.ghosttyStyle)
            builder.withCursorStyleBlink(cursorBlink)
            builder.withWindowPaddingX(min(max(windowPaddingX, 0), 32))
            builder.withWindowPaddingY(min(max(windowPaddingY, 0), 32))
            builder.withCustom("macos-option-as-alt", optionAsAlt ? "true" : "false")
            builder.withCustom("shell-integration", shellIntegration ? "detect" : "none")
            builder.withCustom("scrollback-limit", "\(max(1, scrollbackLimitMB) * 1_000_000)")
            builder.withCustom("copy-on-select", copyOnSelect ? "clipboard" : "false")
            builder.withCustom("clipboard-paste-protection", pasteProtection ? "true" : "false")
        }
    }
}

// MARK: - Live Settings Store

/// Single source of truth for all Mewty settings across the 10 Otty-style categories,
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
        self.values = Self.load(from: self.configFileURL) ?? MewtySettingsValues()
    }

    public func update(_ mutate: (inout MewtySettingsValues) -> Void) {
        var next = values
        mutate(&next)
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
        if let loaded = Self.load(from: configFileURL), loaded != values {
            values = loaded
            NotificationCenter.default.post(name: .mewtySettingsDidChange, object: self)
        }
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
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(values) {
            try? data.write(to: configFileURL, options: .atomic)
        }
    }

    private static func load(from url: URL) -> MewtySettingsValues? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MewtySettingsValues.self, from: data)
    }
}

import Foundation

/// One line in the list of keyboard shortcuts.
public struct ShortcutEntry: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let shortcut: String

    public init(title: String, subtitle: String, shortcut: String) {
        self.title = title
        self.subtitle = subtitle
        self.shortcut = shortcut
    }

    init(title: String, subtitle: String, shortcuts: Shortcut...) {
        self.init(title: title, subtitle: subtitle, shortcut: shortcuts.map(\.description).joined(separator: " / "))
    }
}

/// Named group of shortcuts displayed in Settings -> Shortcuts.
public struct ShortcutGroup: Equatable, Sendable {
    public let title: String
    public let entries: [ShortcutEntry]

    public init(title: String, entries: [ShortcutEntry]) {
        self.title = title
        self.entries = entries
    }
}

/// Explains the keyboard shortcuts of Mewty, and some that Ghostty adds to them.
public enum SettingsShortcutsRegistry {
    public static func groups(settings: MewtySettingsValues) -> [ShortcutGroup] {
        let defaultAgentName = settings.resolvedDefaultAgent.displayTitle

        return [
            ShortcutGroup(
                title: "Tabs & Navigation (Ghostty-Aligned)",
                entries: [
                    ShortcutEntry(
                        title: "Command Palette & Quick Switcher",
                        subtitle: "Fuzzy search tabs, subagents, launch agents & commands (! waiting · > commands)",
                        shortcuts: .commandPalette
                    ),
                    ShortcutEntry(
                        title: "Open Terminal",
                        subtitle: "Open or focus the terminal window and create a new tab",
                        shortcuts: .openTerminal
                    ),
                    ShortcutEntry(
                        title: "New Tab",
                        subtitle: "Open a new shell tab",
                        shortcuts: .newTab
                    ),
                    ShortcutEntry(
                        title: "New Default Agent Tab",
                        subtitle: "Launch a new \(defaultAgentName) coding agent tab",
                        shortcuts: .newDefaultAgentTab
                    ),
                    ShortcutEntry(
                        title: "Close Tab / Close Window",
                        subtitle: "Close active tab or entire window",
                        shortcuts: .closeTab, .closeWindow
                    ),
                    ShortcutEntry(
                        title: "Switch Tab 1–8",
                        subtitle: "Jump directly to tab 1 through 8",
                        shortcut: "\(KeyCombination.goToTab(1)) – \(KeyCombination.goToTab(8))"
                    ),
                    ShortcutEntry(
                        title: "Last Tab",
                        subtitle: "Jump directly to the last tab (Ghostty last_tab)",
                        shortcut: "\(KeyCombination.goToTab(9))"
                    ),
                    ShortcutEntry(
                        title: "Previous / Next Tab",
                        subtitle: "Cycle tabs (supports both Ghostty bindings)",
                        shortcuts: .previousTab, .nextTab
                    ),
                    ShortcutEntry(
                        title: "Cycle Tabs (Control+Tab)",
                        subtitle: "Cycle next or previous tab",
                        shortcuts: .cycleTabsForward, .cycleTabsBackward
                    ),
                    ShortcutEntry(
                        title: "Next Waiting Tab",
                        subtitle: "Jump to the next tab that needs your attention",
                        shortcuts: .nextWaitingTab
                    ),
                ]
            ),
            ShortcutGroup(
                title: "Terminal & Ghostty Native",
                entries: [
                    ShortcutEntry(
                        title: "Clear Screen",
                        subtitle: "Ghostty native clear_screen on active surface",
                        shortcuts: .clearScreen
                    ),
                    ShortcutEntry(
                        title: "Font Size Zoom",
                        subtitle: "Increase, decrease, or reset terminal font size",
                        shortcuts: .increaseFontSize, .decreaseFontSize, .resetFontSize
                    ),
                    ShortcutEntry(
                        title: "Jump to Prompt",
                        subtitle: "Navigate previous or next shell prompt (OSC 133)",
                        shortcut: "⌘↑ / ⌘↓" // Ghostty's own
                    ),
                    ShortcutEntry(
                        title: "Reload Configuration",
                        subtitle: "Hot-reload Ghostty config, Mewty settings & themes",
                        shortcuts: .reloadConfiguration
                    ),
                    ShortcutEntry(
                        title: "Toggle Full Screen",
                        subtitle: "Enter or exit native macOS full screen",
                        shortcuts: .toggleFullScreen
                    ),
                ]
            ),
            ShortcutGroup(
                title: "Panels & Settings",
                entries: [
                    ShortcutEntry(
                        title: "Toggle Left Sidebar",
                        subtitle: "Show or hide the conversation tabs rail",
                        shortcuts: .toggleSidebar
                    ),
                    ShortcutEntry(
                        title: "Toggle Subagent Tree",
                        subtitle: "Expand or collapse subagents under the active tab",
                        shortcuts: .toggleSubagentTree
                    ),
                    ShortcutEntry(
                        title: "Toggle Inbox",
                        subtitle: "Filter tabs needing attention or actively running",
                        shortcuts: .toggleInbox
                    ),
                    ShortcutEntry(
                        title: "Toggle Details Panel",
                        subtitle: "Show or hide right-side Info & Prompts inspector",
                        shortcuts: .toggleDetailsPanel
                    ),
                    ShortcutEntry(
                        title: "Open Settings",
                        subtitle: "Open this Settings window",
                        shortcuts: .openSettings
                    ),
                ]
            ),
        ]
    }
}

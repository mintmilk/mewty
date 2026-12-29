import Foundation

/// Single entry in Mewty's canonical keyboard shortcut catalog.
public struct ShortcutEntry: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let shortcut: String

    public init(title: String, subtitle: String, shortcut: String) {
        self.title = title
        self.subtitle = subtitle
        self.shortcut = shortcut
    }
}

/// Named group of shortcuts displayed in Settings -> Key Bindings.
public struct ShortcutGroup: Equatable, Sendable {
    public let title: String
    public let entries: [ShortcutEntry]

    public init(title: String, entries: [ShortcutEntry]) {
        self.title = title
        self.entries = entries
    }
}

/// Canonical catalog of Mewty and Ghostty-aligned keyboard shortcuts.
public enum SettingsShortcutsRegistry {
    public static func groups(settings: MewtySettingsValues) -> [ShortcutGroup] {
        let defaultAgentName = settings.resolvedDefaultAgent.displayName.capitalized

        return [
            ShortcutGroup(
                title: "Tabs & Navigation (Ghostty-Aligned)",
                entries: [
                    ShortcutEntry(
                        title: "Command Palette & Quick Switcher",
                        subtitle: "Fuzzy search tabs, subagents, launch agents & commands (! waiting · > commands)",
                        shortcut: "⌘⇧P"
                    ),
                    ShortcutEntry(
                        title: "New Window / Reopen Terminal",
                        subtitle: "Open or focus the terminal window and create a new tab",
                        shortcut: "⌘N"
                    ),
                    ShortcutEntry(
                        title: "New Tab",
                        subtitle: "Open a new shell tab",
                        shortcut: "⌘T"
                    ),
                    ShortcutEntry(
                        title: "New Default Agent Tab",
                        subtitle: "Launch a new \(defaultAgentName) coding agent tab",
                        shortcut: "⌘⇧T"
                    ),
                    ShortcutEntry(
                        title: "Close Tab / Close Window",
                        subtitle: "Close active tab or entire window",
                        shortcut: "⌘W / ⌘⇧W"
                    ),
                    ShortcutEntry(
                        title: "Switch Tab 1–8",
                        subtitle: "Jump directly to tab 1 through 8",
                        shortcut: "⌘1 – ⌘8"
                    ),
                    ShortcutEntry(
                        title: "Last Tab",
                        subtitle: "Jump directly to the last tab (Ghostty last_tab)",
                        shortcut: "⌘9"
                    ),
                    ShortcutEntry(
                        title: "Previous / Next Tab",
                        subtitle: "Cycle tabs (supports both Ghostty bindings)",
                        shortcut: "⌘⇧[ / ⌘⇧]"
                    ),
                    ShortcutEntry(
                        title: "Cycle Tabs (Control+Tab)",
                        subtitle: "Cycle next or previous tab",
                        shortcut: "⌃⇥ / ⌃⇧⇥"
                    ),
                    ShortcutEntry(
                        title: "Next Waiting Tab",
                        subtitle: "Jump to the next tab or subagent waiting for input",
                        shortcut: "⌘⇧U"
                    ),
                ]
            ),
            ShortcutGroup(
                title: "Terminal & Ghostty Native",
                entries: [
                    ShortcutEntry(
                        title: "Clear Screen",
                        subtitle: "Ghostty native clear_screen on active surface",
                        shortcut: "⌘K"
                    ),
                    ShortcutEntry(
                        title: "Font Size Zoom",
                        subtitle: "Increase, decrease, or reset terminal font size",
                        shortcut: "⌘+ / ⌘- / ⌘0"
                    ),
                    ShortcutEntry(
                        title: "Jump to Prompt",
                        subtitle: "Navigate previous or next shell prompt (OSC 133)",
                        shortcut: "⌘↑ / ⌘↓"
                    ),
                    ShortcutEntry(
                        title: "Reload Configuration",
                        subtitle: "Hot-reload Ghostty config, Mewty settings & themes",
                        shortcut: "⌘⇧,"
                    ),
                    ShortcutEntry(
                        title: "Toggle Full Screen",
                        subtitle: "Enter or exit native macOS full screen",
                        shortcut: "⌘⌃F"
                    ),
                ]
            ),
            ShortcutGroup(
                title: "Panels & Settings",
                entries: [
                    ShortcutEntry(
                        title: "Toggle Left Sidebar",
                        subtitle: "Show or hide the conversation tabs rail",
                        shortcut: "⌘\\"
                    ),
                    ShortcutEntry(
                        title: "Toggle Subagent Tree",
                        subtitle: "Expand or collapse subagents under the active tab",
                        shortcut: "⌘⇧E"
                    ),
                    ShortcutEntry(
                        title: "Toggle Inbox",
                        subtitle: "Filter tabs needing attention or actively running",
                        shortcut: "⌘⇧I"
                    ),
                    ShortcutEntry(
                        title: "Toggle Details Panel",
                        subtitle: "Show or hide right-side Info & Prompts inspector",
                        shortcut: "⌘⇧R"
                    ),
                    ShortcutEntry(
                        title: "Open Settings",
                        subtitle: "Open this Settings window",
                        shortcut: "⌘,"
                    ),
                ]
            ),
            ShortcutGroup(
                title: "Shell Autocomplete",
                entries: [
                    ShortcutEntry(
                        title: "Accept Suggestion",
                        subtitle: "Insert faded inline ghost text or selected candidate",
                        shortcut: settings.acceptSuggestionKey.displayTitle
                    ),
                    ShortcutEntry(
                        title: "Accept Next Word",
                        subtitle: "Accept only the next word chunk of the inline preview",
                        shortcut: "⌥→"
                    ),
                    ShortcutEntry(
                        title: "Candidate Panel",
                        subtitle: "Open ranked command and path suggestions",
                        shortcut: settings.candidatePanelTrigger.displayTitle
                    ),
                    ShortcutEntry(
                        title: "Resolve Path (Pinyin / Typo)",
                        subtitle: "Resolve non-literal path when enabled",
                        shortcut: "Tab"
                    ),
                ]
            ),
        ]
    }
}

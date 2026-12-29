import AppKit

/// Everything in Mewty that has a key combination of its own, apart from what every Mac app has.
///
/// The menus, hints, and list in Settings get the keys from here. Ghostty is told to leave them alone.
public enum Shortcut: CaseIterable, Sendable {
    case commandPalette
    case openTerminal
    case newTab
    case newDefaultAgentTab
    case closeTab
    case closeWindow
    case quit
    case previousTab
    case nextTab
    case cycleTabsBackward
    case cycleTabsForward
    case nextWaitingTab
    case clearScreen
    case increaseFontSize
    case decreaseFontSize
    case resetFontSize
    case reloadConfiguration
    case toggleFullScreen
    case toggleSidebar
    case toggleSubagentTree
    case toggleInbox
    case toggleDetailsPanel
    case openSettings

    public var keys: KeyCombination {
        switch self {
        case .commandPalette: KeyCombination("p", [.command, .shift])
        case .openTerminal: KeyCombination("n")
        case .newTab: KeyCombination("t")
        case .newDefaultAgentTab: KeyCombination("t", [.command, .shift])
        case .closeTab: KeyCombination("w")
        case .closeWindow: KeyCombination("w", [.command, .shift])
        case .quit: KeyCombination("q")
        case .previousTab: KeyCombination("[", [.command, .shift])
        case .nextTab: KeyCombination("]", [.command, .shift])
        case .cycleTabsBackward: KeyCombination("\t", [.control, .shift])
        case .cycleTabsForward: KeyCombination("\t", [.control])
        case .nextWaitingTab: KeyCombination("u", [.command, .shift])
        case .clearScreen: KeyCombination("k")
        case .increaseFontSize: KeyCombination("=")
        case .decreaseFontSize: KeyCombination("-")
        case .resetFontSize: KeyCombination("0")
        case .reloadConfiguration: KeyCombination(",", [.command, .shift])
        case .toggleFullScreen: KeyCombination("f", [.command, .control])
        case .toggleSidebar: KeyCombination("\\")
        case .toggleSubagentTree: KeyCombination("e", [.command, .shift])
        case .toggleInbox: KeyCombination("i", [.command, .shift])
        case .toggleDetailsPanel: KeyCombination("r", [.command, .shift])
        case .openSettings: KeyCombination(",")
        }
    }

    /// Whether the terminal does this itself, so that Ghostty has to keep its binding.
    var isHandledByGhostty: Bool {
        switch self {
        case .clearScreen, .increaseFontSize, .decreaseFontSize, .resetFontSize: true
        default: false
        }
    }
}

extension Shortcut: CustomStringConvertible {
    public var description: String { keys.description }
}

public struct KeyCombination: Equatable, Sendable {
    /// As in `NSMenuItem.keyEquivalent`.
    public let key: String
    public let modifiers: NSEvent.ModifierFlags

    public init(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Goes to one of the first eight tabs, or with 9 to the last one.
    public static func goToTab(_ slot: Int) -> KeyCombination {
        KeyCombination("\(slot)")
    }

    public static let tabSlots = 1 ... 9
}

extension KeyCombination: CustomStringConvertible {
    private static let modifierNames: [(flag: NSEvent.ModifierFlags, symbol: String, ghosttyName: String)] = [
        (.command, "⌘", "super"), (.control, "⌃", "ctrl"), (.option, "⌥", "alt"), (.shift, "⇧", "shift"),
    ]

    private var heldModifiers: [(flag: NSEvent.ModifierFlags, symbol: String, ghosttyName: String)] {
        Self.modifierNames.filter { modifiers.contains($0.flag) }
    }

    /// The symbols that menus use, such as `⌘⇧P`.
    public var description: String {
        heldModifiers.map(\.symbol).joined() + (key == "\t" ? "⇥" : key.uppercased())
    }

    /// The names that a Ghostty config may use for it. Its own bindings go by either kind of digit.
    var ghosttyTriggers: [String] {
        let names = switch key {
        case "\t": ["tab"]
        case "\\": ["backslash"]
        case "0" ... "9": [key, "digit_\(key)"]
        default: [key]
        }
        return names.map { (heldModifiers.map(\.ghosttyName) + [$0]).joined(separator: "+") }
    }
}

public extension NSMenuItem {
    func setShortcut(_ keys: KeyCombination) {
        keyEquivalent = keys.key
        keyEquivalentModifierMask = keys.modifiers
    }
}

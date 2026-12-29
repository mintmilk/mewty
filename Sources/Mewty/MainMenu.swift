import AppKit
import MewtyCore

@MainActor
final class TabsMenuDelegate: NSObject, NSMenuDelegate {
    private let settings: MewtySettings
    weak var defaultAgentMenuItem: NSMenuItem?

    init(settings: MewtySettings = .shared) {
        self.settings = settings
        super.init()
    }

    func menuNeedsUpdate(_: NSMenu) {
        let name = settings.values.resolvedDefaultAgent.displayName.capitalized
        defaultAgentMenuItem?.title = "New Default Agent Tab (\(name))"
    }
}

@MainActor
enum MainMenu {
    static func make(settings: MewtySettings = .shared) -> (menu: NSMenu, delegate: TabsMenuDelegate) {
        let mainMenu = NSMenu()
        let delegate = TabsMenuDelegate(settings: settings)

        // App Menu (`Mewty -> Settings… ⌘,`, routed via Responder Chain to MainWindowController / AppDelegate)
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Mewty")

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(MainWindowController.openGeneralSettings(_:)),
            keyEquivalent: ","
        )
        appMenu.addItem(settingsItem)

        let reloadConfigItem = NSMenuItem(
            title: "Reload Configuration",
            action: #selector(MainWindowController.reloadConfiguration(_:)),
            keyEquivalent: ","
        )
        reloadConfigItem.keyEquivalentModifierMask = [.command, .shift]
        appMenu.addItem(reloadConfigItem)

        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Mewty", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Mewty", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Tabs / File Menu
        let tabsItem = NSMenuItem()
        let tabsMenu = NSMenu(title: "Tabs")
        tabsMenu.delegate = delegate

        let commandPalette = NSMenuItem(
            title: "Command Palette…",
            action: #selector(MainWindowController.toggleCommandPalette(_:)),
            keyEquivalent: "p"
        )
        commandPalette.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(commandPalette)

        tabsMenu.addItem(.separator())
        tabsMenu.addItem(withTitle: "New Window", action: #selector(AppDelegate.newWindow(_:)), keyEquivalent: "n")
        tabsMenu.addItem(withTitle: "New Tab", action: #selector(MainWindowController.newTab(_:)), keyEquivalent: "t")

        let defaultAgentName = settings.values.resolvedDefaultAgent.displayName.capitalized
        let defaultAgentTab = NSMenuItem(
            title: "New Default Agent Tab (\(defaultAgentName))",
            action: #selector(MainWindowController.newDefaultAgentTab(_:)),
            keyEquivalent: "t"
        )
        defaultAgentTab.keyEquivalentModifierMask = [.command, .shift]
        delegate.defaultAgentMenuItem = defaultAgentTab
        tabsMenu.addItem(defaultAgentTab)

        let agentSubmenuItem = NSMenuItem(title: "New Agent Tab", action: nil, keyEquivalent: "")
        let agentSubmenu = NSMenu(title: "New Agent Tab")
        for agent in AgentKind.codingAgents {
            let item = NSMenuItem(
                title: agent.displayName.capitalized,
                action: #selector(MainWindowController.newAgentTabFromMenuItem(_:)),
                keyEquivalent: ""
            )
            item.representedObject = agent.rawValue
            agentSubmenu.addItem(item)
        }
        agentSubmenuItem.submenu = agentSubmenu
        tabsMenu.addItem(agentSubmenuItem)

        tabsMenu.addItem(.separator())
        tabsMenu.addItem(withTitle: "Close Tab", action: #selector(MainWindowController.closeActiveTab(_:)), keyEquivalent: "w")

        let closeWindowItem = NSMenuItem(
            title: "Close Window",
            action: #selector(MainWindowController.closeCurrentWindow(_:)),
            keyEquivalent: "w"
        )
        closeWindowItem.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(closeWindowItem)

        tabsMenu.addItem(.separator())

        let prevTab = NSMenuItem(
            title: "Previous Tab",
            action: #selector(MainWindowController.selectPreviousTab(_:)),
            keyEquivalent: "["
        )
        prevTab.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(prevTab)

        let nextTab = NSMenuItem(
            title: "Next Tab",
            action: #selector(MainWindowController.selectNextTab(_:)),
            keyEquivalent: "]"
        )
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(nextTab)

        let nextWaitingTab = NSMenuItem(
            title: "Next Waiting Tab",
            action: #selector(MainWindowController.selectNextWaitingTab(_:)),
            keyEquivalent: "u"
        )
        nextWaitingTab.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(nextWaitingTab)

        tabsMenu.addItem(.separator())
        for index in 1 ... 8 {
            let item = NSMenuItem(
                title: "Tab \(index)",
                action: #selector(MainWindowController.selectTabByMenuItem(_:)),
                keyEquivalent: "\(index)"
            )
            item.tag = index
            tabsMenu.addItem(item)
        }
        let lastTabItem = NSMenuItem(
            title: "Last Tab",
            action: #selector(MainWindowController.selectTabByMenuItem(_:)),
            keyEquivalent: "9"
        )
        lastTabItem.tag = 9
        tabsMenu.addItem(lastTabItem)

        tabsMenu.addItem(.separator())
        tabsMenu.addItem(withTitle: "Toggle Sidebar", action: #selector(MainWindowController.toggleSidebar(_:)), keyEquivalent: "\\")

        let subagentTreeItem = NSMenuItem(
            title: "Toggle Subagent Tree",
            action: #selector(MainWindowController.toggleSubagentTree(_:)),
            keyEquivalent: "e"
        )
        subagentTreeItem.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(subagentTreeItem)

        let inboxItem = NSMenuItem(
            title: "Toggle Inbox",
            action: #selector(MainWindowController.toggleInbox(_:)),
            keyEquivalent: "i"
        )
        inboxItem.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(inboxItem)

        let detailsItem = NSMenuItem(
            title: "Toggle Details Panel",
            action: #selector(MainWindowController.toggleDetailsPanel(_:)),
            keyEquivalent: "r"
        )
        detailsItem.keyEquivalentModifierMask = [.command, .shift]
        tabsMenu.addItem(detailsItem)

        tabsMenu.addItem(withTitle: "Details: Info", action: #selector(MainWindowController.showDetailsInfo(_:)), keyEquivalent: "")
        tabsMenu.addItem(withTitle: "Details: Prompts", action: #selector(MainWindowController.showDetailsPrompts(_:)), keyEquivalent: "")

        tabsMenu.addItem(.separator())
        let themesItem = NSMenuItem(
            title: "Appearance & Themes…",
            action: #selector(MainWindowController.openAppearanceSettings(_:)),
            keyEquivalent: ""
        )
        tabsMenu.addItem(themesItem)

        tabsItem.submenu = tabsMenu
        mainMenu.addItem(tabsItem)

        // Edit Menu (routes through first responder -> AppTerminalView / text inputs, matching Ghostty)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Clear Screen", action: #selector(MainWindowController.clearScreen(_:)), keyEquivalent: "k")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Increase Font Size", action: #selector(MainWindowController.increaseFontSize(_:)), keyEquivalent: "=")
        // Hidden `+` alias matches both `⌘⇧=` (US `+`) and `⌘Numpad+` without duplicating the visible Edit menu item.
        let increaseFontPlusAlias = NSMenuItem(
            title: "Increase Font Size",
            action: #selector(MainWindowController.increaseFontSize(_:)),
            keyEquivalent: "+"
        )
        increaseFontPlusAlias.keyEquivalentModifierMask = [.command]
        increaseFontPlusAlias.isHidden = true
        editMenu.addItem(increaseFontPlusAlias)
        editMenu.addItem(withTitle: "Decrease Font Size", action: #selector(MainWindowController.decreaseFontSize(_:)), keyEquivalent: "-")
        editMenu.addItem(withTitle: "Reset Font Size", action: #selector(MainWindowController.resetFontSize(_:)), keyEquivalent: "0")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Window Menu
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        let fullScreenItem = NSMenuItem(
            title: "Toggle Full Screen",
            action: #selector(MainWindowController.toggleWindowFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        windowMenu.addItem(fullScreenItem)
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.windowsMenu = windowMenu
        return (mainMenu, delegate)
    }
}

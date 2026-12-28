import AppKit
import WispCore

@MainActor
final class AppMenuActions: NSObject, NSMenuDelegate {
    static let shared = AppMenuActions()

    var onOpenSettings: ((SettingsSection?) -> Void)?
    weak var defaultAgentMenuItem: NSMenuItem?

    @objc func handleOpenSettings() {
        onOpenSettings?(nil)
    }

    @objc func handleOpenAppearanceSettings() {
        onOpenSettings?(.appearance)
    }

    func menuNeedsUpdate(_: NSMenu) {
        let name = WispSettings.shared.values.resolvedDefaultAgent.displayName.capitalized
        defaultAgentMenuItem?.title = "New Default Agent Tab (\(name))"
    }
}

@MainActor
enum MainMenu {
    static func make() -> NSMenu {
        let mainMenu = NSMenu()

        // App Menu (`Wisp → Settings… ⌘,` matching Otty)
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Wisp")

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(AppMenuActions.handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = AppMenuActions.shared
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Wisp", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Wisp", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Tabs / File Menu
        let tabsItem = NSMenuItem()
        let tabsMenu = NSMenu(title: "Tabs")
        tabsMenu.delegate = AppMenuActions.shared

        tabsMenu.addItem(withTitle: "New Tab", action: #selector(MainWindowController.newTab(_:)), keyEquivalent: "t")

        let defaultAgentName = WispSettings.shared.values.resolvedDefaultAgent.displayName.capitalized
        let defaultAgentTab = NSMenuItem(
            title: "New Default Agent Tab (\(defaultAgentName))",
            action: #selector(MainWindowController.newDefaultAgentTab(_:)),
            keyEquivalent: "T"
        )
        defaultAgentTab.keyEquivalentModifierMask = [.command, .shift]
        AppMenuActions.shared.defaultAgentMenuItem = defaultAgentTab
        tabsMenu.addItem(defaultAgentTab)

        let agentSubmenuItem = NSMenuItem(title: "New Agent Tab", action: nil, keyEquivalent: "")
        let agentSubmenu = NSMenu(title: "New Agent Tab")
        agentSubmenu.addItem(withTitle: "Claude", action: #selector(MainWindowController.newClaudeTab(_:)), keyEquivalent: "")
        agentSubmenu.addItem(withTitle: "Codex", action: #selector(MainWindowController.newCodexTab(_:)), keyEquivalent: "")
        agentSubmenu.addItem(withTitle: "Pi", action: #selector(MainWindowController.newPiTab(_:)), keyEquivalent: "")
        agentSubmenu.addItem(withTitle: "Agy", action: #selector(MainWindowController.newAgyTab(_:)), keyEquivalent: "")
        agentSubmenuItem.submenu = agentSubmenu
        tabsMenu.addItem(agentSubmenuItem)

        tabsMenu.addItem(.separator())
        tabsMenu.addItem(withTitle: "Close Tab", action: #selector(MainWindowController.closeActiveTab(_:)), keyEquivalent: "w")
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
        for index in 1 ... 9 {
            let item = NSMenuItem(
                title: "Tab \(index)",
                action: #selector(MainWindowController.selectTabByMenuItem(_:)),
                keyEquivalent: "\(index)"
            )
            item.tag = index
            tabsMenu.addItem(item)
        }

        tabsMenu.addItem(.separator())
        tabsMenu.addItem(withTitle: "Toggle Sidebar", action: #selector(MainWindowController.toggleSidebar(_:)), keyEquivalent: "\\")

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
            action: #selector(AppMenuActions.handleOpenAppearanceSettings),
            keyEquivalent: ""
        )
        themesItem.target = AppMenuActions.shared
        tabsMenu.addItem(themesItem)

        tabsItem.submenu = tabsMenu
        mainMenu.addItem(tabsItem)

        // Edit Menu (routes through first responder -> AppTerminalView)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Window Menu
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.windowsMenu = windowMenu
        return mainMenu
    }
}

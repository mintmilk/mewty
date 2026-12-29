import AppKit
import MewtyCore

@MainActor
final class MainMenuDelegate: NSObject, NSMenuDelegate {
    private let settings: MewtySettings
    weak var groupMenu: NSMenu?

    init(settings: MewtySettings) {
        self.settings = settings
    }

    var newAgentTitle: String {
        "New \(settings.values.resolvedDefaultAgent.displayTitle) Tab"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let controller = (NSApp.keyWindow?.windowController as? MainWindowController)
            ?? (NSApp.mainWindow?.windowController as? MainWindowController)
        if menu === groupMenu {
            controller?.updateGroupMenu(menu)
            return
        }
        for item in menu.items {
            if let submenu = item.submenu, submenu === groupMenu {
                item.isHidden = controller == nil
                continue
            }
            switch item.action {
            case #selector(MainWindowController.newDefaultAgentTab(_:)):
                item.title = newAgentTitle
            case #selector(MainWindowController.closeActiveTab(_:)):
                item.title = controller == nil ? "Close" : "Close Tab"
            case #selector(MainWindowController.closeCurrentWindow(_:)):
                item.isHidden = controller == nil
            case #selector(MainWindowController.toggleSidebar(_:)):
                item.title = controller?.railView.isHidden == false ? "Hide Sidebar" : "Show Sidebar"
            case #selector(MainWindowController.toggleInbox(_:)):
                item.state = controller?.railView.isInboxMode == true ? .on : .off
            case #selector(MainWindowController.toggleSubagentTree(_:)):
                let expanded = controller?.tabStore.activeSession?.isSubagentTreeExpanded == true
                item.title = expanded ? "Collapse Subagents" : "Expand Subagents"
            case #selector(MainWindowController.toggleDetailsPanel(_:)):
                item.title = controller?.detailsPanelView.isHidden == false ? "Hide Details" : "Show Details"
            case #selector(MainWindowController.toggleWindowFullScreen(_:)):
                let fullScreen = controller?.window?.styleMask.contains(.fullScreen) == true
                item.title = fullScreen ? "Exit Full Screen" : "Enter Full Screen"
            default:
                break
            }
        }
    }
}

@MainActor
enum MainMenu {
    static func make(settings: MewtySettings = .shared) -> (menu: NSMenu, delegate: MainMenuDelegate) {
        let menu = NSMenu()
        let delegate = MainMenuDelegate(settings: settings)
        configureApp(menu.submenu("Mewty"))
        configureTabs(menu.submenu("Tabs"), delegate: delegate)
        configureEdit(menu.submenu("Edit"))
        configureView(menu.submenu("View"), delegate: delegate)

        let window = menu.submenu("Window")
        window.command("Minimize", #selector(NSWindow.performMiniaturize(_:)), KeyCombination("m"))
        window.command("Zoom", #selector(NSWindow.performZoom(_:)))
        window.addItem(.separator())
        window.command("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = window

        let help = menu.submenu("Help")
        help.command("Keyboard Shortcuts…", #selector(AppDelegate.showKeyboardShortcuts(_:)))
        NSApp.helpMenu = help
        return (menu, delegate)
    }

    private static func configureApp(_ menu: NSMenu) {
        menu.command(AboutWindow.menuTitle, #selector(AppDelegate.showAbout(_:)))
        menu.addItem(.separator())
        menu.command("Settings…", #selector(MainWindowController.openGeneralSettings(_:)), .openSettings)
        menu.command("Reload Configuration", #selector(MainWindowController.reloadConfiguration(_:)), .reloadConfiguration)
        menu.addItem(.separator())
        NSApp.servicesMenu = menu.submenu("Services")
        menu.addItem(.separator())
        menu.command("Hide Mewty", #selector(NSApplication.hide(_:)), KeyCombination("h"))
        menu.command("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), KeyCombination("h", [.command, .option]))
        menu.command("Show All", #selector(NSApplication.unhideAllApplications(_:)))
        menu.addItem(.separator())
        menu.command("Quit Mewty", #selector(NSApplication.terminate(_:)), .quit)
    }

    private static func configureTabs(_ menu: NSMenu, delegate: MainMenuDelegate) {
        menu.delegate = delegate
        menu.command("Open Terminal", #selector(AppDelegate.newWindow(_:)), .openTerminal)
        menu.command("New Tab", #selector(MainWindowController.newTab(_:)), .newTab)
        menu.command(delegate.newAgentTitle, #selector(MainWindowController.newDefaultAgentTab(_:)), .newDefaultAgentTab)
        let agents = menu.submenu("New Agent Tab")
        for agent in AgentKind.codingAgents {
            let item = agents.command(agent.displayTitle, #selector(MainWindowController.newAgentTabFromMenuItem(_:)))
            item.representedObject = agent.rawValue
        }

        menu.addItem(.separator())
        menu.command("Previous Tab", #selector(MainWindowController.selectPreviousTab(_:)), .previousTab)
        menu.command("Next Tab", #selector(MainWindowController.selectNextTab(_:)), .nextTab)
        menu.command("Next Waiting Tab", #selector(MainWindowController.selectNextWaitingTab(_:)), .nextWaitingTab)
        let jump = menu.submenu("Go to Tab")
        for slot in KeyCombination.tabSlots {
            let title = slot == 9 ? "Last Tab" : "Tab \(slot)"
            jump.command(title, #selector(MainWindowController.selectTabByMenuItem(_:)), .goToTab(slot)).tag = slot
        }
        let group = menu.submenu("Group")
        group.delegate = delegate
        delegate.groupMenu = group

        menu.addItem(.separator())
        menu.command("Close Tab", #selector(MainWindowController.closeActiveTab(_:)), .closeTab)
        let closeWindow = menu.command("Close Window", #selector(MainWindowController.closeCurrentWindow(_:)), .closeWindow)
        closeWindow.allowsKeyEquivalentWhenHidden = true
    }

    private static func configureEdit(_ menu: NSMenu) {
        menu.command("Undo", Selector(("undo:")), KeyCombination("z"))
        menu.command("Redo", Selector(("redo:")), KeyCombination("z", [.command, .shift]))
        menu.addItem(.separator())
        menu.command("Cut", #selector(NSText.cut(_:)), KeyCombination("x"))
        menu.command("Copy", #selector(NSText.copy(_:)), KeyCombination("c"))
        menu.command("Paste", #selector(NSText.paste(_:)), KeyCombination("v"))
        menu.command("Select All", #selector(NSResponder.selectAll(_:)), KeyCombination("a"))
        menu.addItem(.separator())
        menu.command("Clear Screen", #selector(MainWindowController.clearScreen(_:)), .clearScreen)
    }

    private static func configureView(_ menu: NSMenu, delegate: MainMenuDelegate) {
        menu.delegate = delegate
        menu.command("Command Palette…", #selector(MainWindowController.toggleCommandPalette(_:)), .commandPalette)
        menu.addItem(.separator())
        menu.command("Show Sidebar", #selector(MainWindowController.toggleSidebar(_:)), .toggleSidebar)
        menu.command("Inbox", #selector(MainWindowController.toggleInbox(_:)), .toggleInbox)
        menu.command("Expand Subagents", #selector(MainWindowController.toggleSubagentTree(_:)), .toggleSubagentTree)
        menu.command("Show Details", #selector(MainWindowController.toggleDetailsPanel(_:)), .toggleDetailsPanel)
        let details = menu.submenu("Details Panel")
        details.command("Info", #selector(MainWindowController.showDetailsInfo(_:)))
        details.command("Prompts", #selector(MainWindowController.showDetailsPrompts(_:)))

        menu.addItem(.separator())
        menu.command("Increase Font Size", #selector(MainWindowController.increaseFontSize(_:)), .increaseFontSize)
        let plus = menu.command("Increase Font Size", #selector(MainWindowController.increaseFontSize(_:)), KeyCombination("+"))
        plus.isHidden = true
        plus.allowsKeyEquivalentWhenHidden = true
        menu.command("Decrease Font Size", #selector(MainWindowController.decreaseFontSize(_:)), .decreaseFontSize)
        menu.command("Reset Font Size", #selector(MainWindowController.resetFontSize(_:)), .resetFontSize)
        menu.command("Appearance & Themes…", #selector(MainWindowController.openAppearanceSettings(_:)))
        menu.addItem(.separator())
        menu.command("Enter Full Screen", #selector(MainWindowController.toggleWindowFullScreen(_:)), .toggleFullScreen)
    }
}

private extension NSMenu {
    func submenu(_ title: String) -> NSMenu {
        let menu = NSMenu(title: title)
        addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        return menu
    }

    @discardableResult
    func command(_ title: String, _ action: Selector, _ shortcut: Shortcut) -> NSMenuItem {
        command(title, action, shortcut.keys)
    }

    @discardableResult
    func command(_ title: String, _ action: Selector, _ keys: KeyCombination? = nil) -> NSMenuItem {
        let item = addItem(withTitle: title, action: action, keyEquivalent: "")
        if let keys {
            item.setShortcut(keys)
        }
        return item
    }
}

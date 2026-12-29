import AppKit

/// The choices for putting a tab into a group, shared by its context menu and the menu bar.
@MainActor
enum TabGroupMenu {
    static func fill(
        _ menu: NSMenu,
        tabID: UUID,
        groups: [TabGroup],
        currentGroupID: UUID?,
        theme: MewtyTheme,
        perform: @escaping (TabRailAction) -> Void
    ) {
        menu.removeAllItems()
        for group in groups {
            let item = ActionMenuItem(title: group.name) {
                perform(.moveTabToGroup(tabID: tabID, groupID: group.id))
            }
            item.image = TabGroupColorDotRenderer.menuDotImage(color: group.color.color(for: theme))
            item.state = group.id == currentGroupID ? .on : .off
            menu.addItem(item)
        }
        if !groups.isEmpty {
            menu.addItem(.separator())
        }
        menu.addItem(ActionMenuItem(title: "New Group") {
            perform(.createGroup(tabID: tabID))
        })
        if currentGroupID != nil {
            menu.addItem(ActionMenuItem(title: "Remove from Group") {
                perform(.removeTabFromGroup(tabID))
            })
        }
    }
}

/// A menu item that carries what it does.
@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(performHandler), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func performHandler() {
        handler()
    }
}

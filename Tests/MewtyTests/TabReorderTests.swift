import AppKit
import Testing
@testable import MewtyCore

@Suite("Reordering Tabs")
@MainActor
struct TabReorderTests {
    private func makeStore(tabs count: Int) throws -> (store: TabStore, ids: [UUID], settings: MewtySettings) {
        let settings = MewtySettings(configFileURL: try makeTemporaryDirectory().appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings, sessionFactory: { StubSession(profile: $0) })
        let ids = (0 ..< count).map { _ in store.createTab(profile: .shell(workingDirectory: "/tmp/project")).id }
        return (store, ids, settings)
    }

    @Test("A tab moves among its siblings without entering or leaving a group")
    func movesAmongSiblings() throws {
        let (store, ids, _) = try makeStore(tabs: 5)
        var order: [UUID] { store.sessions.map(\.id) }
        let group = try #require(store.createGroup(forTabID: ids[1]))
        store.moveTabToGroup(tabID: ids[2], groupID: group.id)
        store.selectTab(id: ids[0])
        #expect(order == ids)

        // A whole group is one step for a tab outside of it.
        store.moveTab(id: ids[0], to: 1)
        #expect(order == [ids[1], ids[2], ids[0], ids[3], ids[4]])
        #expect(store.activeTabID == ids[0])
        store.moveTab(id: ids[4], to: 0)
        #expect(order == [ids[4], ids[1], ids[2], ids[0], ids[3]])

        // Within the group, and never out of it.
        store.moveTab(id: ids[1], to: 99)
        #expect(order == [ids[4], ids[2], ids[1], ids[0], ids[3]])
        #expect(store.tabIDs(inGroup: group.id) == [ids[2], ids[1]])
        store.moveTab(id: ids[1], to: -1)
        #expect(store.tabIDs(inGroup: group.id) == [ids[1], ids[2]])

        var changes = 0
        store.onScopedChange = { _ in changes += 1 }
        store.moveTab(id: ids[1], to: 0)
        store.moveTab(id: UUID(), to: 0)
        #expect(changes == 0)
    }

    @Test("A group moves among top-level siblings while preserving member order, collapsed state, and active tab")
    func movesGroupsAmongTopLevelSiblings() throws {
        let (store, ids, _) = try makeStore(tabs: 6)
        var order: [UUID] { store.sessions.map(\.id) }
        let group1 = try #require(store.createGroup(forTabID: ids[1]))
        store.moveTabToGroup(tabID: ids[2], groupID: group1.id)
        let group2 = try #require(store.createGroup(forTabID: ids[4]))
        store.moveTabToGroup(tabID: ids[5], groupID: group2.id)
        store.toggleGroupCollapsed(id: group2.id)
        store.selectTab(id: ids[0])
        #expect(order == ids)
        #expect(store.groups.map(\.id) == [group1.id, group2.id])

        // Move collapsed group2 to the very top, crossing ungrouped tabs and group1.
        store.moveGroup(id: group2.id, to: 0)
        #expect(order == [ids[4], ids[5], ids[0], ids[1], ids[2], ids[3]])
        #expect(store.groups.map(\.id) == [group2.id, group1.id])
        #expect(store.groups.first { $0.id == group2.id }?.isCollapsed == true)
        #expect(store.tabIDs(inGroup: group2.id) == [ids[4], ids[5]])
        #expect(store.tabIDs(inGroup: group1.id) == [ids[1], ids[2]])
        #expect(store.activeTabID == ids[0])

        // Clamp upper and lower target indices.
        store.moveGroup(id: group1.id, to: 99)
        #expect(order == [ids[4], ids[5], ids[0], ids[3], ids[1], ids[2]])
        #expect(store.groups.map(\.id) == [group2.id, group1.id])

        store.moveGroup(id: group1.id, to: -5)
        #expect(order == [ids[1], ids[2], ids[4], ids[5], ids[0], ids[3]])
        #expect(store.groups.map(\.id) == [group1.id, group2.id])

        var changes = 0
        store.onScopedChange = { _ in changes += 1 }
        store.moveGroup(id: group1.id, to: 0)
        store.moveGroup(id: UUID(), to: 0)
        #expect(changes == 0)
    }

    @Test("TabDropTarget moves tabs into, across, and out of groups atomically")
    func movesTabsAcrossGroupsAndTopLevel() throws {
        let (store, ids, _) = try makeStore(tabs: 6)
        var order: [UUID] { store.sessions.map(\.id) }
        let group1 = try #require(store.createGroup(forTabID: ids[1]))
        store.moveTabToGroup(tabID: ids[2], groupID: group1.id)
        let group2 = try #require(store.createGroup(forTabID: ids[4]))
        store.selectTab(id: ids[5])
        // Layout: [t0, G1(t1, t2), t3, G2(t4), t5]

        // Ungrouped into group at index 0.
        store.moveTab(id: ids[0], to: .inGroup(groupID: group1.id, index: 0))
        #expect(store.tabIDs(inGroup: group1.id) == [ids[0], ids[1], ids[2]])
        #expect(order == [ids[0], ids[1], ids[2], ids[3], ids[4], ids[5]])

        // Ungrouped into group at middle index.
        store.moveTab(id: ids[3], to: .inGroup(groupID: group1.id, index: 2))
        #expect(store.tabIDs(inGroup: group1.id) == [ids[0], ids[1], ids[3], ids[2]])

        // Non-active tab moved into collapsed group keeps it collapsed.
        store.toggleGroupCollapsed(id: group2.id)
        store.moveTab(id: ids[2], to: .inGroup(groupID: group2.id, index: Int.max))
        #expect(store.tabIDs(inGroup: group2.id) == [ids[4], ids[2]])
        #expect(store.groups.first { $0.id == group2.id }?.isCollapsed == true)

        // Active tab moved into collapsed group auto-expands it.
        store.moveTab(id: ids[5], to: .inGroup(groupID: group2.id, index: 1))
        #expect(store.tabIDs(inGroup: group2.id) == [ids[4], ids[5], ids[2]])
        #expect(store.groups.first { $0.id == group2.id }?.isCollapsed == false)

        // Detach grouped tab to top-level slot between G1 and G2.
        store.moveTab(id: ids[0], to: .topLevel(index: 1))
        #expect(store.group(forTabID: ids[0]) == nil)
        #expect(order == [ids[1], ids[3], ids[0], ids[4], ids[5], ids[2]])

        // Detach sole member of a group prunes that group cleanly.
        let soloGroup = try #require(store.createGroup(forTabID: ids[0]))
        var changes = 0
        store.onScopedChange = { _ in changes += 1 }
        // Staying in its own solo group or targeting an unknown group is a no-op.
        store.moveTab(id: ids[0], to: .inGroup(groupID: soloGroup.id, index: 0))
        store.moveTab(id: ids[0], to: .inGroup(groupID: UUID(), index: 0))
        store.moveTab(id: UUID(), to: .topLevel(index: 0))
        #expect(changes == 0)

        store.moveTab(id: ids[0], to: .topLevel(index: 0))
        #expect(changes == 1)
        #expect(store.group(forTabID: ids[0]) == nil)
        #expect(!store.groups.contains { $0.id == soloGroup.id })
        #expect(order == [ids[0], ids[1], ids[3], ids[4], ids[5], ids[2]])

        // No-op when already at that top-level index.
        store.moveTab(id: ids[0], to: .topLevel(index: 0))
        #expect(changes == 1)
    }

    /// Drags with the mouse from one point of the window through others, and lets go at the last one.
    private func drag(
        _ points: [NSPoint],
        in window: NSWindow,
        afterEach check: (Int) throws -> Void = { _ in }
    ) throws {
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        let content = try #require(window.contentView)
        let start = try #require(points.first)
        let view = try #require(content.hitTest(content.superview?.convert(start, from: nil) ?? start))
        view.mouseDown(with: try event(.leftMouseDown, at: start))
        for (index, point) in points.enumerated().dropFirst() {
            view.mouseDragged(with: try event(.leftMouseDragged, at: point))
            try check(index)
        }
        view.mouseUp(with: try event(.leftMouseUp, at: try #require(points.last)))
    }

    @Test("Dragging a row shows where it goes and moves it on release without selecting it, while a click still selects")
    func draggingRows() throws {
        let (store, ids, settings) = try makeStore(tabs: 4)
        let group = try #require(store.createGroup(forTabID: ids[1]))
        store.moveTabToGroup(tabID: ids[2], groupID: group.id)
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        let rail = controller.railView
        window.layoutIfNeeded()
        var order: [UUID] { store.sessions.map(\.id) }

        func center(_ id: UUID) throws -> NSPoint {
            window.layoutIfNeeded()
            let row = try #require(rail.rowViewsByID[id])
            return row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        }

        #expect(store.activeTabID == ids[3])
        let first = try center(ids[0])
        let last = try center(ids[3])

        // A little shaking is still a click.
        try drag([first, NSPoint(x: first.x, y: first.y - 2), first], in: window)
        #expect(store.activeTabID == ids[0])
        #expect(order == ids)
        store.selectTab(id: ids[3])

        func rowFrame(_ id: UUID) throws -> NSRect {
            let row = try #require(rail.rowViewsByID[id])
            return row.convert(row.bounds, to: nil)
        }
        func line() -> NSRect? {
            rail.dropIndicator.isHidden ? nil : rail.dropIndicator.convert(rail.dropIndicator.bounds, to: nil)
        }

        // Below the last tab, back to its own place, and then between the group and the last tab.
        // Nothing moves until the mouse button is released.
        let below = NSPoint(x: first.x, y: last.y - 5)
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: KeyCode.escape
        ))
        for interruption in 0 ..< 3 {
            try drag([first, below, below], in: window) { step in
                if step == 1 {
                    #expect(line() != nil)
                    switch interruption {
                    case 0: NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                    case 1: #expect(controller.handleKeyDown(escape))
                    default: controller.toggleSidebar(nil)
                    }
                }
                #expect(line() == nil)
                #expect(rail.rowViewsByID[ids[0]]?.alphaValue == 1)
            }
            if rail.isHidden { controller.toggleSidebar(nil) }
            #expect(order == ids)
            #expect(store.activeTabID == ids[3])
        }
        #expect(!controller.handleKeyDown(escape))

        let betweenGroupAndLast = NSPoint(x: first.x, y: try (rowFrame(ids[2]).minY + rowFrame(ids[3]).maxY) / 2)
        try drag([first, below, first, betweenGroupAndLast], in: window) { step in
            #expect(order == ids)
            #expect(rail.rowViewsByID[ids[0]]?.alphaValue == 0.5)
            switch step {
            case 1:
                #expect(try #require(line()).midY <= rowFrame(ids[3]).minY + 1)
            case 2:
                #expect(line() == nil)
            default:
                let y = try #require(line()).midY
                #expect(try y < rowFrame(ids[2]).minY && y > rowFrame(ids[3]).maxY)
                #expect(rail.groupHeaderViewsByID[group.id]?.currentDropHighlight == .inactive)
                // An update in the meantime leaves the line where it is.
                store.renameTab(id: ids[3], title: "Renamed")
                #expect(line()?.midY == y)
            }
        }
        #expect(order == [ids[1], ids[2], ids[0], ids[3]])
        #expect(store.group(forTabID: ids[0]) == nil)
        #expect(line() == nil)
        #expect(rail.rowViewsByID[ids[0]]?.alphaValue == 1)
        #expect(store.activeTabID == ids[3])

        // Dragging a grouped tab within its group shows an indented line and keeps group membership.
        let member = try center(ids[1])
        let lowerOfMember2 = NSPoint(x: member.x, y: try rowFrame(ids[2]).minY + 4)
        let stackMinX = rail.stackView.convert(rail.stackView.bounds, to: nil).minX
        try drag([member, lowerOfMember2], in: window) { _ in
            let indicator = try #require(line())
            #expect(indicator.minX > stackMinX + 5)
            #expect(rail.groupHeaderViewsByID[group.id]?.currentDropHighlight == .subtle)
            #expect(try abs(indicator.midY - rowFrame(ids[2]).minY) <= 2)
        }
        #expect(order == [ids[2], ids[1], ids[0], ids[3]])
        #expect(store.tabIDs(inGroup: group.id) == [ids[2], ids[1]])
        #expect(rail.groupHeaderViewsByID[group.id]?.currentDropHighlight == .inactive)

        // Closing the tab in the middle of a drag ends it.
        let closing = try center(ids[3])
        try drag([closing, try center(ids[2])], in: window) { _ in
            #expect(line() != nil)
            store.closeTab(id: ids[3])
            #expect(line() == nil)
        }
        #expect(order == [ids[2], ids[1], ids[0]])

        // The Inbox has an order of its own.
        for session in store.sessions {
            (session as? StubSession)?.status = .waitingInput
        }
        rail.update(snapshots: store.snapshots)
        rail.setInboxMode(true)
        #expect(rail.visibleTabIDs == order)
        let listed = try center(ids[2])
        try drag([listed, NSPoint(x: listed.x, y: 0)], in: window) { _ in
            #expect(line() == nil)
            #expect(rail.rowViewsByID[ids[2]]?.alphaValue == 1)
        }
        #expect(order == [ids[2], ids[1], ids[0]])
    }

    @Test("Dragging a group header dims the whole group, moves it without toggling collapse, and cancels cleanly")
    func draggingGroupHeaders() throws {
        let (store, ids, settings) = try makeStore(tabs: 6)
        let group1 = try #require(store.createGroup(forTabID: ids[1]))
        store.moveTabToGroup(tabID: ids[2], groupID: group1.id)
        let group2 = try #require(store.createGroup(forTabID: ids[4]))
        store.moveTabToGroup(tabID: ids[5], groupID: group2.id)
        store.selectTab(id: ids[3])

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        let rail = controller.railView
        window.layoutIfNeeded()
        var order: [UUID] { store.sessions.map(\.id) }

        func groupCenter(_ id: UUID) throws -> NSPoint {
            window.layoutIfNeeded()
            let header = try #require(rail.groupHeaderViewsByID[id])
            return header.convert(NSPoint(x: header.bounds.midX, y: header.bounds.midY), to: nil)
        }
        func rowFrame(_ id: UUID) throws -> NSRect {
            let row = try #require(rail.rowViewsByID[id])
            return row.convert(row.bounds, to: nil)
        }
        func groupFrame(_ id: UUID) throws -> NSRect {
            let header = try #require(rail.groupHeaderViewsByID[id])
            return header.convert(header.bounds, to: nil)
        }
        func line() -> NSRect? {
            rail.dropIndicator.isHidden ? nil : rail.dropIndicator.convert(rail.dropIndicator.bounds, to: nil)
        }

        // A small shake on the group header still counts as a click (toggles collapse).
        let g1Start = try groupCenter(group1.id)
        try drag([g1Start, NSPoint(x: g1Start.x, y: g1Start.y - 2), g1Start], in: window)
        #expect(store.groups.first { $0.id == group1.id }?.isCollapsed == true)
        #expect(order == ids)
        // Click again to expand back.
        try drag([g1Start, g1Start], in: window)
        #expect(store.groups.first { $0.id == group1.id }?.isCollapsed == false)

        // Interruptions cancel group drag and restore alpha on header + all member tabs.
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: KeyCode.escape
        ))
        let g1Center = try groupCenter(group1.id)
        let belowAll = NSPoint(x: g1Center.x, y: try rowFrame(ids[5]).minY - 5)
        for interruption in 0 ..< 3 {
            try drag([g1Center, belowAll, belowAll], in: window) { step in
                if step == 1 {
                    #expect(line() != nil)
                    #expect(rail.groupHeaderViewsByID[group1.id]?.alphaValue == 0.5)
                    #expect(rail.rowViewsByID[ids[1]]?.alphaValue == 0.5)
                    #expect(rail.rowViewsByID[ids[2]]?.alphaValue == 0.5)
                    switch interruption {
                    case 0: NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                    case 1: #expect(controller.handleKeyDown(escape))
                    default: controller.toggleSidebar(nil)
                    }
                }
                #expect(line() == nil)
                #expect(rail.groupHeaderViewsByID[group1.id]?.alphaValue == 1)
                #expect(rail.rowViewsByID[ids[1]]?.alphaValue == 1)
                #expect(rail.rowViewsByID[ids[2]]?.alphaValue == 1)
            }
            if rail.isHidden { controller.toggleSidebar(nil) }
            #expect(order == ids)
            #expect(store.groups.first { $0.id == group1.id }?.isCollapsed == false)
        }

        // Drag expanded group1 between t3 and group2, back to itself, then below group2.
        let betweenT3AndG2 = NSPoint(x: g1Center.x, y: try rowFrame(ids[3]).minY - 2)
        try drag([g1Center, betweenT3AndG2, g1Center, belowAll], in: window) { step in
            #expect(order == ids)
            #expect(rail.groupHeaderViewsByID[group1.id]?.alphaValue == 0.5)
            #expect(rail.rowViewsByID[ids[1]]?.alphaValue == 0.5)
            #expect(rail.rowViewsByID[ids[2]]?.alphaValue == 0.5)
            #expect(rail.rowViewsByID[ids[3]]?.alphaValue == 1)
            switch step {
            case 1:
                let y = try #require(line()).midY
                #expect(try y < rowFrame(ids[3]).minY && y > groupFrame(group2.id).maxY)
            case 2:
                #expect(line() == nil)
            default:
                #expect(try #require(line()).midY <= rowFrame(ids[5]).minY + 1)
            }
        }
        #expect(order == [ids[0], ids[3], ids[4], ids[5], ids[1], ids[2]])
        #expect(store.groups.map(\.id) == [group2.id, group1.id])
        #expect(store.groups.first { $0.id == group1.id }?.isCollapsed == false)
        #expect(store.activeTabID == ids[3])
        #expect(line() == nil)
        #expect(rail.groupHeaderViewsByID[group1.id]?.alphaValue == 1)
        #expect(rail.rowViewsByID[ids[1]]?.alphaValue == 1)
        #expect(rail.rowViewsByID[ids[2]]?.alphaValue == 1)

        // Drag collapsed group2 to the very top without expanding it.
        store.toggleGroupCollapsed(id: group2.id)
        let g2Collapsed = try groupCenter(group2.id)
        let aboveAll = NSPoint(x: g2Collapsed.x, y: try rowFrame(ids[0]).maxY + 5)
        try drag([g2Collapsed, aboveAll], in: window) { _ in
            #expect(rail.groupHeaderViewsByID[group2.id]?.alphaValue == 0.5)
            let y = try #require(line()).midY
            #expect(y >= (try rowFrame(ids[0]).maxY) - 1)
        }
        #expect(order == [ids[4], ids[5], ids[0], ids[3], ids[1], ids[2]])
        #expect(store.groups.map(\.id) == [group2.id, group1.id])
        #expect(store.groups.first { $0.id == group2.id }?.isCollapsed == true)
        #expect(store.activeTabID == ids[3])
        #expect(rail.groupHeaderViewsByID[group2.id]?.alphaValue == 1)

        // Ungrouping mid-drag cancels cleanly and restores former member tabs' alpha to 1.
        let g1BeforeUngroup = try groupCenter(group1.id)
        try drag([g1BeforeUngroup, aboveAll], in: window) { _ in
            #expect(line() != nil)
            #expect(rail.rowViewsByID[ids[1]]?.alphaValue == 0.5)
            #expect(rail.rowViewsByID[ids[2]]?.alphaValue == 0.5)
            store.ungroup(id: group1.id)
            #expect(line() == nil)
            #expect(rail.rowViewsByID[ids[1]]?.alphaValue == 1)
            #expect(rail.rowViewsByID[ids[2]]?.alphaValue == 1)
        }
        #expect(order == [ids[4], ids[5], ids[0], ids[3], ids[1], ids[2]])

        // Active inline rename does not initiate a group drag (click on header padding commits rename only).
        rail.beginInlineRename(forGroupID: group2.id)
        let g2Header = try #require(rail.groupHeaderViewsByID[group2.id])
        #expect(g2Header.isEditingTitle)
        let g2Padding = g2Header.convert(NSPoint(x: 2, y: g2Header.bounds.midY), to: nil)
        let belowEditing = NSPoint(x: g2Padding.x, y: try rowFrame(ids[2]).minY - 5)
        try drag([g2Padding, belowEditing], in: window) { _ in
            #expect(line() == nil)
            #expect(rail.groupHeaderViewsByID[group2.id]?.alphaValue == 1)
        }
        #expect(!g2Header.isEditingTitle)
        #expect(order == [ids[4], ids[5], ids[0], ids[3], ids[1], ids[2]])
    }

    @Test("Dragging tabs into expanded and collapsed groups, across groups, and out to ungrouped space")
    func draggingTabsIntoAcrossAndOutOfGroups() throws {
        let (store, ids, settings) = try makeStore(tabs: 6)
        let group1 = try #require(store.createGroup(forTabID: ids[1]))
        store.moveTabToGroup(tabID: ids[2], groupID: group1.id)
        let group2 = try #require(store.createGroup(forTabID: ids[3]))
        store.moveTabToGroup(tabID: ids[4], groupID: group2.id)
        store.selectTab(id: ids[5])
        // Layout: [t0, G1(t1, t2), G2(t3, t4), t5]

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        let rail = controller.railView
        window.layoutIfNeeded()
        var order: [UUID] { store.sessions.map(\.id) }

        func center(_ id: UUID) throws -> NSPoint {
            window.layoutIfNeeded()
            let row = try #require(rail.rowViewsByID[id])
            return row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        }
        func rowFrame(_ id: UUID) throws -> NSRect {
            window.layoutIfNeeded()
            let row = try #require(rail.rowViewsByID[id])
            return row.convert(row.bounds, to: nil)
        }
        func groupFrame(_ id: UUID) throws -> NSRect {
            window.layoutIfNeeded()
            let header = try #require(rail.groupHeaderViewsByID[id])
            return header.convert(header.bounds, to: nil)
        }
        func line() -> NSRect? {
            rail.dropIndicator.isHidden ? nil : rail.dropIndicator.convert(rail.dropIndicator.bounds, to: nil)
        }
        let stackMinX = rail.stackView.convert(rail.stackView.bounds, to: nil).minX

        // 1. Drag ungrouped t0 onto lower half of expanded G1 header -> inserts at G1 index 0 with indented line.
        let t0Start = try center(ids[0])
        let g1LowerHeader = NSPoint(x: t0Start.x, y: try groupFrame(group1.id).minY + 4)
        try drag([t0Start, g1LowerHeader], in: window) { _ in
            let indicator = try #require(line())
            #expect(indicator.minX > stackMinX + 5)
            #expect(rail.groupHeaderViewsByID[group1.id]?.currentDropHighlight == .subtle)
        }
        #expect(store.tabIDs(inGroup: group1.id) == [ids[0], ids[1], ids[2]])
        #expect(order == [ids[0], ids[1], ids[2], ids[3], ids[4], ids[5]])
        #expect(rail.groupHeaderViewsByID[group1.id]?.currentDropHighlight == .inactive)

        // 2. Drag ungrouped t5 between t0 and t1 inside expanded G1.
        let t5Start = try center(ids[5])
        let betweenT0AndT1 = NSPoint(x: t5Start.x, y: try (rowFrame(ids[0]).minY + rowFrame(ids[1]).maxY) / 2)
        try drag([t5Start, betweenT0AndT1], in: window) { _ in
            let indicator = try #require(line())
            #expect(indicator.minX > stackMinX + 5)
            #expect(rail.groupHeaderViewsByID[group1.id]?.currentDropHighlight == .subtle)
        }
        #expect(store.tabIDs(inGroup: group1.id) == [ids[0], ids[5], ids[1], ids[2]])

        // 3. Collapse G2: hovering middle of G2 header highlights capsule (no line); top edge shows full-width line.
        store.toggleGroupCollapsed(id: group2.id)
        let t2Start = try center(ids[2])
        let g2Rect = try groupFrame(group2.id)
        let g2TopEdge = NSPoint(x: t2Start.x, y: g2Rect.maxY - 2)
        let g2Middle = NSPoint(x: t2Start.x, y: g2Rect.midY)
        try drag([t2Start, g2TopEdge, g2Middle], in: window) { step in
            if step == 1 {
                let indicator = try #require(line())
                #expect(abs(indicator.minX - stackMinX) <= 1)
                #expect(rail.groupHeaderViewsByID[group2.id]?.currentDropHighlight == .inactive)
            } else {
                #expect(line() == nil)
                #expect(rail.groupHeaderViewsByID[group2.id]?.currentDropHighlight == .capsule)
            }
        }
        // Non-active t2 joined collapsed G2 without expanding it.
        #expect(store.tabIDs(inGroup: group2.id) == [ids[3], ids[4], ids[2]])
        #expect(store.groups.first { $0.id == group2.id }?.isCollapsed == true)
        #expect(rail.groupHeaderViewsByID[group2.id]?.currentDropHighlight == .inactive)

        // 4. Cancelling drag over collapsed G2 clears capsule highlight cleanly.
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: KeyCode.escape
        ))
        let t0ForCancel = try center(ids[0])
        let g2MidForCancel = NSPoint(x: t0ForCancel.x, y: try groupFrame(group2.id).midY)
        try drag([t0ForCancel, g2MidForCancel, g2MidForCancel], in: window) { step in
            if step == 1 {
                #expect(rail.groupHeaderViewsByID[group2.id]?.currentDropHighlight == .capsule)
                #expect(controller.handleKeyDown(escape))
            }
            #expect(rail.groupHeaderViewsByID[group2.id]?.currentDropHighlight == .inactive)
        }
        #expect(store.tabIDs(inGroup: group1.id) == [ids[0], ids[5], ids[1]])

        // 5. Dragging ACTIVE tab t5 onto collapsed G2 appends it and auto-expands G2.
        let t5ActiveStart = try center(ids[5])
        let g2MidForActive = NSPoint(x: t5ActiveStart.x, y: try groupFrame(group2.id).midY)
        try drag([t5ActiveStart, g2MidForActive], in: window) { _ in
            #expect(line() == nil)
            #expect(rail.groupHeaderViewsByID[group2.id]?.currentDropHighlight == .capsule)
        }
        #expect(store.tabIDs(inGroup: group2.id) == [ids[3], ids[4], ids[2], ids[5]])
        #expect(store.groups.first { $0.id == group2.id }?.isCollapsed == false)

        // 6. Drag grouped t0 out of G1 into the 14pt gap between G1 and G2.
        let t0DetachStart = try center(ids[0])
        let gapBetweenG1AndG2 = NSPoint(
            x: t0DetachStart.x,
            y: try (rowFrame(ids[1]).minY + groupFrame(group2.id).maxY) / 2
        )
        try drag([t0DetachStart, gapBetweenG1AndG2], in: window) { _ in
            let indicator = try #require(line())
            #expect(abs(indicator.minX - stackMinX) <= 1)
            #expect(rail.groupHeaderViewsByID[group1.id]?.currentDropHighlight == .inactive)
            #expect(rail.groupHeaderViewsByID[group2.id]?.currentDropHighlight == .inactive)
        }
        #expect(store.group(forTabID: ids[0]) == nil)
        #expect(store.tabIDs(inGroup: group1.id) == [ids[1]])
        #expect(order == [ids[1], ids[0], ids[3], ids[4], ids[2], ids[5]])

        // 7. Drag sole member t1 of G1: inside G1 is a no-op; above G1 header detaches and prunes G1.
        let t1SoloStart = try center(ids[1])
        let insideSoloG1 = NSPoint(x: t1SoloStart.x, y: try groupFrame(group1.id).minY + 4)
        let aboveSoloG1 = NSPoint(x: t1SoloStart.x, y: try groupFrame(group1.id).maxY + 4)
        try drag([t1SoloStart, insideSoloG1, aboveSoloG1], in: window) { step in
            if step == 1 {
                #expect(line() == nil)
            } else {
                let indicator = try #require(line())
                #expect(abs(indicator.minX - stackMinX) <= 1)
            }
        }
        #expect(store.group(forTabID: ids[1]) == nil)
        #expect(!store.groups.contains { $0.id == group1.id })
        #expect(order == [ids[1], ids[0], ids[3], ids[4], ids[2], ids[5]])
    }

    @Test("⌃⇥ and ⌃⇧⇥ switch tabs, also with Caps Lock on")
    func controlTab() throws {
        let (store, ids, settings) = try makeStore(tabs: 3)
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)

        func press(_ modifiers: NSEvent.ModifierFlags) throws -> Bool {
            controller.handleKeyDown(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\t",
                charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: KeyCode.tab
            )))
        }

        #expect(try press(.control))
        #expect(store.activeTabID == ids[0])
        #expect(try press([.control, .shift]))
        #expect(store.activeTabID == ids[2])
        #expect(try press([.control, .capsLock]))
        #expect(store.activeTabID == ids[0])
        #expect(try press([.control, .shift, .capsLock]))
        #expect(store.activeTabID == ids[2])
        #expect(try !press([]))
        #expect(try !press([.control, .option]))
    }
}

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

        try drag([first, below, first, NSPoint(x: first.x, y: last.y + 50)], in: window) { step in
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
                // An update in the meantime leaves the line where it is.
                store.renameTab(id: ids[3], title: "Renamed")
                #expect(line()?.midY == y)
            }
        }
        #expect(order == [ids[1], ids[2], ids[0], ids[3]])
        #expect(line() == nil)
        #expect(rail.rowViewsByID[ids[0]]?.alphaValue == 1)
        #expect(store.activeTabID == ids[3])

        // A tab of a group stops at the end of its group.
        let member = try center(ids[1])
        try drag([member, NSPoint(x: member.x, y: 0)], in: window) { _ in
            let y = try #require(line()).midY
            #expect(try abs(y - rowFrame(ids[2]).minY) <= 1)
        }
        #expect(order == [ids[2], ids[1], ids[0], ids[3]])
        #expect(store.tabIDs(inGroup: group.id) == [ids[2], ids[1]])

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

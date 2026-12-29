import AppKit
import Darwin
import Foundation
import Testing
@testable import MewtyCore

@MainActor
private final class LayerTestSession: TabSessionProviding {
    let id = UUID()
    var workingDirectory: String
    var resolvedWorkingDirectory: String
    var projectName: String
    var gitBranch: String? = "main"
    var agentKind: AgentKind
    var status: AgentStatus
    var baseTitle: String
    var customTitle: String?
    var agentTitle: String?
    var ttyName: String?
    var foregroundPID: pid_t?
    var trackedAgentPID: pid_t?
    var sessionID: String?
    var transcriptPath: String?
    var promptHistory: [PromptHistoryEntry] = []
    var latestNotification: String?
    var hasUnreadNotification = false
    var isTabSelected = false
    var subagents: [SubagentNode] = []
    var isSubagentTreeExpanded = true
    var hasExited = false
    var terminateCallCount = 0

    var onChange: ((any TabSessionProviding) -> Void)?
    var onExited: ((any TabSessionProviding) -> Void)?

    var displayTitle: String {
        if let customTitle, !customTitle.isEmpty {
            return customTitle
        }
        if agentKind != .shell, let agentTitle, !agentTitle.isEmpty {
            return agentTitle
        }
        return baseTitle
    }

    init(profile: TabLaunchProfile) {
        let dir = profile.workingDirectory ?? "/tmp/project"
        self.workingDirectory = dir
        self.resolvedWorkingDirectory = dir
        let name = (dir as NSString).lastPathComponent
        self.projectName = name
        self.agentKind = profile.agentKind
        self.status = profile.agentKind == .shell ? .idle : .running
        self.baseTitle = profile.agentKind == .shell ? name : "\(name) · \(profile.agentKind.displayName)"
        self.customTitle = profile.titleOverride
    }

    func setCustomTitle(_ title: String?) {
        customTitle = title
        onChange?(self)
    }

    func applyHookEvent(_: HookEvent) {}
    func markNotificationsRead() { hasUnreadNotification = false }
    func jumpToPrompt(id _: String) -> Bool { false }
    func currentProcessTree() -> [ProcessDescriptor] { [] }

    func terminate() {
        terminateCallCount += 1
        hasExited = true
    }
}

@MainActor
private func makeEnterExitEvent(
    type: NSEvent.EventType,
    in view: NSView,
    localPoint: NSPoint
) throws -> NSEvent {
    let windowPoint = view.convert(localPoint, to: nil)
    return try #require(NSEvent.enterExitEvent(
        with: type,
        location: windowPoint,
        modifierFlags: [],
        timestamp: 0,
        windowNumber: view.window?.windowNumber ?? 0,
        context: nil,
        eventNumber: 1,
        trackingNumber: 1,
        userData: nil
    ))
}

@MainActor
private func makeMouseEvent(
    type: NSEvent.EventType,
    in view: NSView,
    localPoint: NSPoint,
    buttonNumber: Int,
    modifiers: NSEvent.ModifierFlags = []
) throws -> NSEvent {
    let windowPoint = view.convert(localPoint, to: nil)
    return try #require(NSEvent.mouseEvent(
        with: type,
        location: windowPoint,
        modifierFlags: modifiers,
        timestamp: 0,
        windowNumber: view.window?.windowNumber ?? 0,
        context: nil,
        eventNumber: 1,
        clickCount: 1,
        pressure: type == .otherMouseUp || type == .leftMouseUp ? 0 : 1
    ).flatMap { base in
        guard let cg = base.cgEvent else { return base }
        cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(buttonNumber))
        return NSEvent(cgEvent: cg)
    })
}

@MainActor
private func triggerMenuItem(_ item: NSMenuItem) {
    guard let action = item.action, let target = item.target as? NSObject else {
        Issue.record("Menu item '\(item.title)' missing target/action")
        return
    }
    _ = target.perform(action, with: item)
}

@MainActor
private func makeIsolatedSettings() throws -> (settings: MewtySettings, tempDir: URL) {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mewty-tab-layers-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
    return (settings, tempDir)
}

@Suite("Middle-Click Close, Tab Context Menu, Leading Tag Bar & Vector Layer Groups")
@MainActor
struct TabInteractionsAndLayersTests {
    // MARK: - 1. Middle-Click Close & Close Confirmation Inheritance

    @Test("Middle-click closes idle tabs directly, inherits close confirmation for active/agent tabs, cancels on drag-off, and ignores side buttons")
    func middleClickClosesTabAndInheritsConfirmation() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var created: [LayerTestSession] = []
        let store = TabStore(settings: settings) { profile in
            let session = LayerTestSession(profile: profile)
            created.append(session)
            return session
        }

        let idleShell = store.createTab(profile: .shell(workingDirectory: "/tmp/alpha")) as! LayerTestSession
        let runningClaude = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/beta")) as! LayerTestSession
        let activeShell = store.createTab(profile: .shell(workingDirectory: "/tmp/gamma")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }

        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        var confirmPrompts: [(title: String, message: String, confirmTitle: String)] = []
        var shouldConfirmClose = false
        controller.closeConfirmationHandlerForTesting = { title, message, confirmTitle in
            confirmPrompts.append((title, message, confirmTitle))
            return shouldConfirmClose
        }

        // Rename running Claude tab to verify close confirmation inherits renamed title!
        store.renameTab(id: runningClaude.id, title: "Auth Migration")
        window.contentView?.layoutSubtreeIfNeeded()

        // 1. Middle-click down + drag OFF + release outside -> MUST NOT close!
        let idleRow = try #require(controller.railView.rowViewsForTesting[idleShell.id])
        let insidePt = NSPoint(x: idleRow.bounds.midX, y: idleRow.bounds.midY)
        let outsidePt = NSPoint(x: idleRow.bounds.maxX + 40, y: idleRow.bounds.maxY + 40)

        idleRow.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: idleRow, localPoint: insidePt, buttonNumber: 2))
        idleRow.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: idleRow, localPoint: outsidePt, buttonNumber: 2))
        idleRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: idleRow, localPoint: outsidePt, buttonNumber: 2))
        #expect(store.sessions.count == 3)
        #expect(idleShell.terminateCallCount == 0)

        // 2. Side mouse button (buttonNumber 3 / 4) -> MUST NOT close!
        idleRow.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: idleRow, localPoint: insidePt, buttonNumber: 3))
        idleRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: idleRow, localPoint: insidePt, buttonNumber: 3))
        #expect(store.sessions.count == 3)

        // 3. Stray otherMouseUp without prior otherMouseDown -> MUST NOT close!
        idleRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: idleRow, localPoint: insidePt, buttonNumber: 2))
        #expect(store.sessions.count == 3)

        // 4. Genuine middle-click on background idle shell tab -> closes immediately WITHOUT prompt, preserving active tab!
        #expect(store.activeTabID == activeShell.id)
        idleRow.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: idleRow, localPoint: insidePt, buttonNumber: 2))
        idleRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: idleRow, localPoint: insidePt, buttonNumber: 2))
        #expect(confirmPrompts.isEmpty)
        #expect(idleShell.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [runningClaude.id, activeShell.id])
        #expect(store.activeTabID == activeShell.id)

        // 5. Middle-click on background running Claude tab -> prompts with custom name; Cancel keeps tab alive!
        let claudeRow = try #require(controller.railView.rowViewsForTesting[runningClaude.id])
        let claudeCenter = NSPoint(x: claudeRow.bounds.midX, y: claudeRow.bounds.midY)
        shouldConfirmClose = false
        claudeRow.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: claudeRow, localPoint: claudeCenter, buttonNumber: 2))
        claudeRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: claudeRow, localPoint: claudeCenter, buttonNumber: 2))
        #expect(confirmPrompts.count == 1)
        #expect(confirmPrompts[0].title == "Close Active Tab?")
        #expect(confirmPrompts[0].message.contains("Auth Migration"))
        #expect(confirmPrompts[0].message.contains("running claude agent"))
        #expect(runningClaude.terminateCallCount == 0)
        #expect(store.sessions.count == 2)
        #expect(store.activeTabID == activeShell.id)

        // 6. Middle-click again and Confirm -> closes ONLY the background Claude tab!
        shouldConfirmClose = true
        claudeRow.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: claudeRow, localPoint: claudeCenter, buttonNumber: 2))
        claudeRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: claudeRow, localPoint: claudeCenter, buttonNumber: 2))
        #expect(confirmPrompts.count == 2)
        #expect(runningClaude.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [activeShell.id])
        #expect(store.activeTabID == activeShell.id)

        // 7. Honors ignoreIdleAgentsOnClose & confirmBeforeClosingActiveTabs settings!
        let idleAgent = store.createTab(profile: .agent(.codex, workingDirectory: "/tmp/delta")) as! LayerTestSession
        idleAgent.status = .idle
        window.contentView?.layoutSubtreeIfNeeded()

        // Default (ignoreIdleAgentsOnClose == false) -> prompts for idle agent
        shouldConfirmClose = false
        let codexRow = try #require(controller.railView.rowViewsForTesting[idleAgent.id])
        let codexCenter = NSPoint(x: codexRow.bounds.midX, y: codexRow.bounds.midY)
        codexRow.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: codexRow, localPoint: codexCenter, buttonNumber: 2))
        codexRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: codexRow, localPoint: codexCenter, buttonNumber: 2))
        #expect(confirmPrompts.count == 3)
        #expect(idleAgent.terminateCallCount == 0)

        // Setting ignoreIdleAgentsOnClose = true -> closes idle agent immediately without prompting!
        settings.update { $0.ignoreIdleAgentsOnClose = true }
        codexRow.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: codexRow, localPoint: codexCenter, buttonNumber: 2))
        codexRow.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: codexRow, localPoint: codexCenter, buttonNumber: 2))
        #expect(confirmPrompts.count == 3)
        #expect(idleAgent.terminateCallCount == 1)
    }

    // MARK: - 2. Right-Click Menu, Leading Tag Vertical Line, Inline Rename & Copy Folder Path

    @Test("Right-click context menu supports Rename, Reset Name, Leading Tag Vertical Bar, Group, Copy live CWD, Subagents toggle, and Close Tab")
    func rightClickMenuActionsAndLeadingTagStripeGeometry() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .agent(.claude, workingDirectory: "/Users/dev/frontend")) as! LayerTestSession
        tabA.resolvedWorkingDirectory = "/Users/dev/frontend/packages/web"
        tabA.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/Users/dev/backend")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }

        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        var copiedPaths: [String] = []
        controller.copyToPasteboardForTesting = { copiedPaths.append($0) }

        var closePromptCount = 0
        controller.closeConfirmationHandlerForTesting = { _, _, _ in
            closePromptCount += 1
            return false
        }

        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let menuA = rowA.makeContextMenu()
        let topTitles = menuA.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(topTitles.contains("Rename…"))
        #expect(!topTitles.contains("Reset Name")) // not yet custom renamed
        #expect(topTitles.contains("Tag"))
        #expect(topTitles.contains("Group"))
        #expect(topTitles.contains("Copy Working Folder Path"))
        #expect(topTitles.contains("Collapse Subagents (⌘⇧E)"))
        #expect(topTitles.contains("Close Tab"))

        // Tab without subagents omits Subagents menu item cleanly.
        let rowB = try #require(controller.railView.rowViewsForTesting[tabB.id])
        let topTitlesB = rowB.makeContextMenu().items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(!topTitlesB.contains { $0.contains("Subagents") })

        // 1. Copy Working Folder Path -> copies live resolvedWorkingDirectory (not stale launch CWD)!
        let copyItem = try #require(menuA.items.first { $0.title == "Copy Working Folder Path" })
        triggerMenuItem(copyItem)
        #expect(copiedPaths == ["/Users/dev/frontend/packages/web"])

        // 2. Tag submenu -> every Illustrator color has non-template vertical bar image; applying Red places vertical bar at start of tab!
        let tagSubmenu = try #require(menuA.items.first { $0.title == "Tag" }?.submenu)
        let redItem = try #require(tagSubmenu.items.first { $0.title == "Red" })
        #expect(redItem.image != nil)
        #expect(redItem.image?.isTemplate == false)
        let clearItemBefore = try #require(tagSubmenu.items.first { $0.title == "Clear Tag" })
        #expect(clearItemBefore.isEnabled == false)

        triggerMenuItem(redItem)
        window.contentView?.layoutSubtreeIfNeeded()

        #expect(store.snapshots.first(where: { $0.id == tabA.id })?.tag == TabTag(color: .red))
        #expect(rowA.tagStripeBarView.isHidden == false)
        #expect(rowA.indicatorBarView.isHidden == true) // never overlaps tag vertical bar!
        // Tag vertical bar MUST sit at the leading start of the tab, left of the status dot!
        #expect(rowA.tagStripeBarView.frame.minX == 2)
        #expect(rowA.tagStripeBarView.frame.width == 3)
        #expect(rowA.tagStripeBarView.frame.maxX < rowA.statusDotView.frame.minX)

        // Verify Tag menu now checks Red and enables Clear Tag; clearing hides tagStripeBarView.
        let menuAfterTag = rowA.makeContextMenu()
        let tagMenuAfter = try #require(menuAfterTag.items.first { $0.title == "Tag" }?.submenu)
        #expect(tagMenuAfter.items.first { $0.title == "Red" }?.state == .on)
        let clearItemAfter = try #require(tagMenuAfter.items.first { $0.title == "Clear Tag" })
        #expect(clearItemAfter.isEnabled == true)
        triggerMenuItem(clearItemAfter)
        #expect(rowA.tagStripeBarView.isHidden == true)

        // 3. Inline Rename -> commit updates tab title, window/stage header, and reveals Reset Name!
        let renameItem = try #require(menuAfterTag.items.first { $0.title == "Rename…" })
        triggerMenuItem(renameItem)
        #expect(rowA.isEditingTitleForTesting == true)
        #expect(rowA.renameTextField.isHidden == false)
        #expect(rowA.titleTextField.isHidden == true)

        // Background metadata tick during inline edit must NOT clobber active typing!
        rowA.renameTextField.stringValue = "Vector UI"
        tabA.status = .waitingInput
        tabA.onChange?(tabA)
        #expect(rowA.isEditingTitleForTesting == true)
        #expect(rowA.renameTextField.stringValue == "Vector UI")

        rowA.finishInlineRename(commit: true)
        #expect(rowA.isEditingTitleForTesting == false)
        #expect(store.displayTitle(for: tabA) == "Vector UI")
        #expect(store.snapshots.first(where: { $0.id == tabA.id })?.customTitle == "Vector UI")

        // Escape cancels inline rename without altering custom title!
        rowA.beginInlineRename()
        rowA.renameTextField.stringValue = "Should Discard"
        rowA.finishInlineRename(commit: false)
        #expect(store.displayTitle(for: tabA) == "Vector UI")

        // Reset Name restores dynamic auto title!
        let menuRenamed = rowA.makeContextMenu()
        let resetItem = try #require(menuRenamed.items.first { $0.title == "Reset Name" })
        triggerMenuItem(resetItem)
        #expect(store.snapshots.first(where: { $0.id == tabA.id })?.customTitle == nil)
        #expect(store.displayTitle(for: tabA) == "frontend · claude")

        // Confirming unchanged auto title keeps customTitle == nil (never locks dynamic title).
        rowA.beginInlineRename()
        rowA.finishInlineRename(commit: true)
        #expect(store.snapshots.first(where: { $0.id == tabA.id })?.customTitle == nil)

        // 4. Close Tab in context menu inherits close confirmation!
        let closeItem = try #require(menuRenamed.items.first { $0.title == "Close Tab" })
        triggerMenuItem(closeItem)
        #expect(closePromptCount == 1)
        #expect(tabA.terminateCallCount == 0)
    }

    // MARK: - 3. Adobe Illustrator Vector Layer Grouping Model & Contiguity Invariants

    @Test("TabStore maintains contiguous group ordering, sequential Illustrator layer colors, auto-pruning, and auto-expand on selection")
    func vectorLayerGroupingInvariants() throws {
        let store = TabStore { LayerTestSession(profile: $0) }
        let a = store.createTab(profile: .shell(workingDirectory: "/tmp/a"))
        let b = store.createTab(profile: .shell(workingDirectory: "/tmp/b"))
        let c = store.createTab(profile: .shell(workingDirectory: "/tmp/c"))
        let d = store.createTab(profile: .shell(workingDirectory: "/tmp/d"))

        // 1. Default layer naming & Adobe Illustrator color cycle
        let g1 = try #require(store.createGroup(tabIDs: [a.id, c.id]))
        #expect(g1.name == "Layer 1")
        #expect(g1.color == .lightBlue)
        // Non-adjacent tabs [a, c] coalesce contiguously at a's anchor: [(G1: a, c), b, d]
        #expect(store.sessions.map(\.id) == [a.id, c.id, b.id, d.id])

        // 2. Assigning b into G1 places it at the end of G1: [(G1: a, c, b), d]
        store.assignTab(id: b.id, toGroup: g1.id)
        #expect(store.sessions.map(\.id) == [a.id, c.id, b.id, d.id])
        #expect(store.tabIDs(inGroup: g1.id) == [a.id, c.id, b.id])

        // 3. Removing MIDDLE tab c from G1 keeps G1 strictly contiguous: [(G1: a, b), c, d]!
        store.removeTabFromGroup(id: c.id)
        #expect(store.sessions.map(\.id) == [a.id, b.id, c.id, d.id])
        #expect(store.tabIDs(inGroup: g1.id) == [a.id, b.id])

        // 4. Creating Layer 2 from tagged tab c inherits c's tag color (Orange)!
        store.setTag(TabTag(color: .orange), forTab: c.id)
        let g2 = try #require(store.createGroup(tabIDs: [c.id]))
        #expect(g2.name == "Layer 2")
        #expect(g2.color == .orange)

        // 5. Creating Layer 3 without tag picks next unused Illustrator color (Red, skipping Light Blue & Orange)!
        let g3 = try #require(store.createGroup(tabIDs: [d.id]))
        #expect(g3.name == "Layer 3")
        #expect(g3.color == .red)

        // 6. Splitting middle tab out of G1 into a new group keeps ALL groups contiguous!
        store.assignTab(id: c.id, toGroup: g1.id) // g2 is now empty -> auto-pruned!
        #expect(store.groups.map(\.id) == [g1.id, g3.id])
        #expect(store.tabIDs(inGroup: g1.id) == [a.id, b.id, c.id])

        let g4 = try #require(store.createGroup(name: "Split Middle", color: .violet, tabIDs: [b.id]))
        #expect(store.tabIDs(inGroup: g1.id) == [a.id, c.id])
        #expect(store.tabIDs(inGroup: g4.id) == [b.id])
        #expect(store.sessions.map(\.id) == [a.id, c.id, b.id, d.id])

        // 7. Collapsing G1 and selecting tab `a` inside it auto-expands G1!
        store.selectTab(id: d.id)
        store.setGroupCollapsed(id: g1.id, collapsed: true)
        #expect(store.groups.first(where: { $0.id == g1.id })?.isCollapsed == true)
        store.selectTabShortcut(slot: 1) // ⌘1 -> tab `a`
        #expect(store.activeTabID == a.id)
        #expect(store.groups.first(where: { $0.id == g1.id })?.isCollapsed == false)

        // 8. Closing last member of g4 auto-prunes g4!
        store.closeTab(id: b.id)
        #expect(!store.groups.contains(where: { $0.id == g4.id }))

        // 9. Creating a new tab inside G1 inherits G1 member's working directory even when another tab is active!
        store.selectTab(id: d.id)
        let newInG1 = store.createTab(profile: .shell(), inGroup: g1.id)
        #expect(newInG1.workingDirectory == "/tmp/c")
        #expect(store.tabIDs(inGroup: g1.id) == [a.id, c.id, newInG1.id])

        // 10. Ungroup dissolves G1 while keeping every tab alive!
        let countBeforeUngroup = store.sessions.count
        store.ungroup(id: g1.id)
        #expect(store.sessions.count == countBeforeUngroup)
        #expect(!store.groups.contains(where: { $0.id == g1.id }))
    }

    // MARK: - 4. TabRailView Layer UI, Dual Group+Tag Vertical Stripes, Subagent Rail & Batch Group Close

    @Test("TabRailView renders Illustrator layer headers, dual group+tag stripes, continuous subagent rails, collapsed alerts, Inbox inheritance, and group close confirmation")
    func railViewVectorLayersVisualAndInteractiveBehavior() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/frontend")) as! LayerTestSession
        tabA.status = .waitingInput
        tabA.subagents = [SubagentNode(id: "sub-fe", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/web")) as! LayerTestSession
        let tabC = store.createTab(profile: .shell(workingDirectory: "/tmp/ops")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }

        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        // Create "Frontend" layer via right-click Group -> New Group… hook!
        controller.newGroupPromptHandlerForTesting = { _, _ in
            (name: "Frontend", color: .cyan)
        }
        let rowABefore = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let groupSubmenu = try #require(rowABefore.makeContextMenu().items.first { $0.title == "Group" }?.submenu)
        let newGroupItem = try #require(groupSubmenu.items.first { $0.title == "New Group…" })
        triggerMenuItem(newGroupItem)

        let frontendGroup = try #require(store.groups.first)
        #expect(frontendGroup.name == "Frontend")
        #expect(frontendGroup.color == .cyan)

        // Move tabB into Frontend via tabB's right-click Group menu, and give tabA its own Magenta tag!
        store.assignTab(id: tabB.id, toGroup: frontendGroup.id)
        store.setTag(TabTag(color: .magenta), forTab: tabA.id)
        window.contentView?.layoutSubtreeIfNeeded()

        #expect(controller.railView.visibleGroupIDsForTesting == [frontendGroup.id])
        #expect(controller.railView.visibleTabIDsForTesting == [tabA.id, tabB.id, tabC.id])
        #expect(controller.railView.visibleSubagentIDsForTesting == ["sub-fe"])

        // Verify Illustrator dual vertical lines on tagged+grouped tabA:
        // outer group rail at x=2, inner tag stripe at x=9, status dot at x=17 (zero overlap!)
        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        #expect(rowA.groupRailBarView.isHidden == false)
        #expect(rowA.tagStripeBarView.isHidden == false)
        #expect(rowA.indicatorBarView.isHidden == true)
        #expect(rowA.groupRailBarView.frame.minX == 2)
        #expect(rowA.tagStripeBarView.frame.minX == 9)
        #expect(rowA.groupRailBarView.frame.maxX < rowA.tagStripeBarView.frame.minX)
        #expect(rowA.tagStripeBarView.frame.maxX < rowA.statusDotView.frame.minX)

        // Verify grouped-only tabB has outer group rail, no tag stripe, and indented status dot.
        let rowB = try #require(controller.railView.rowViewsForTesting[tabB.id])
        #expect(rowB.groupRailBarView.isHidden == false)
        #expect(rowB.tagStripeBarView.isHidden == true)
        #expect(rowB.statusDotView.frame.minX == 16)

        // Verify subagent under grouped tabA continues the group rail seamlessly!
        let subRow = try #require(controller.railView.subagentRowViewForTesting(tabID: tabA.id, subagentID: "sub-fe"))
        #expect(subRow.groupRailBarView.isHidden == false)
        #expect(subRow.groupRailBarView.frame.minX == 2)

        // Verify Group Header collapse hides member tabs + subagents, surfaces collapsed attention dot,
        // and keeps true shortcut badge `3` on ungrouped tabC!
        let header = try #require(controller.railView.groupHeaderViewsForTesting[frontendGroup.id])
        #expect(header.countTextField.stringValue == "2")
        #expect(header.collapsedStatusDotView.isHidden == true)

        header.performAction() // click header to collapse!
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.railView.visibleTabIDsForTesting == [tabC.id])
        #expect(controller.railView.visibleSubagentIDsForTesting.isEmpty)
        #expect(header.collapsedStatusDotView.isHidden == false) // tabA is waitingInput!
        let rowC = try #require(controller.railView.rowViewsForTesting[tabC.id])
        #expect(rowC.indexTextField.stringValue == "3")

        // Inline rename on Group Header (ignores empty, commits valid name).
        header.beginInlineRename()
        header.renameTextField.stringValue = "   "
        header.finishInlineRename(commit: true)
        #expect(store.groups.first?.name == "Frontend")

        header.beginInlineRename()
        header.renameTextField.stringValue = "Client Layer"
        header.finishInlineRename(commit: true)
        #expect(store.groups.first?.name == "Client Layer")

        // Inbox mode hides group headers and still shows leading vertical tag/layer color bar!
        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.railView.visibleGroupIDsForTesting.isEmpty)
        let inboxRowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        #expect(inboxRowA.tagStripeBarView.isHidden == false)
        #expect(inboxRowA.tagStripeBarView.frame.minX == 2)
        controller.railView.setInboxMode(false)
        window.contentView?.layoutSubtreeIfNeeded()

        // QuickSwitcher indexes group name and tag color name!
        let catalog = QuickSwitcherSearchEngine.buildCatalog(snapshots: store.snapshots)
        let groupFiltered = QuickSwitcherSearchEngine.filter(items: catalog, query: "Client Layer")
        #expect(groupFiltered.contains { $0.action == .selectTab(tabA.id) })
        let tagFiltered = QuickSwitcherSearchEngine.filter(items: catalog, query: "Magenta")
        #expect(tagFiltered.contains { $0.action == .selectTab(tabA.id) })

        // Group Header right-click -> Close All Tabs in Group inherits close confirmation!
        var groupClosePrompts: [(title: String, message: String, confirmTitle: String)] = []
        var confirmGroupClose = false
        controller.closeConfirmationHandlerForTesting = { title, message, confirmTitle in
            groupClosePrompts.append((title, message, confirmTitle))
            return confirmGroupClose
        }

        let headerMenu = header.makeContextMenu()
        let closeAllItem = try #require(headerMenu.items.first { $0.title == "Close All Tabs in Group" })
        triggerMenuItem(closeAllItem)
        #expect(groupClosePrompts.count == 1)
        #expect(groupClosePrompts[0].confirmTitle == "Close 2 Tabs")
        #expect(store.sessions.count == 3) // cancelled!

        confirmGroupClose = true
        triggerMenuItem(closeAllItem)
        #expect(store.sessions.map(\.id) == [tabC.id])
        #expect(store.groups.isEmpty)
        #expect(tabA.terminateCallCount == 1)
        #expect(tabB.terminateCallCount == 1)
    }

    // MARK: - 5. Live TerminalSession Custom Title Override

    @Test("TerminalSession.setCustomTitle overrides dynamic OSC/project titles and resets cleanly on blank input")
    func terminalSessionCustomTitleLifecycle() {
        let session = TerminalSession(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"))
        defer { session.terminate() }

        let defaultTitle = session.displayTitle
        #expect(session.customTitle == nil)

        session.terminalDidChangeTitle("⠋ Dynamic Task")
        #expect(session.displayTitle == "Dynamic Task")

        session.setCustomTitle("  Pinned Layer\nName  ")
        #expect(session.customTitle == "Pinned Layer Name")
        #expect(session.displayTitle == "Pinned Layer Name")

        // New OSC title must NOT overwrite user's explicit custom title!
        session.terminalDidChangeTitle("✳ Other OSC Title")
        #expect(session.displayTitle == "Pinned Layer Name")

        // Clearing custom title (whitespace/nil) restores latest live agent title!
        session.setCustomTitle("   ")
        #expect(session.customTitle == nil)
        #expect(session.displayTitle == "Other OSC Title")

        // Fallback check for empty title reset
        session.setCustomTitle(nil)
        #expect(session.customTitle == nil)
        #expect(defaultTitle.contains("claude"))

        // Initial launch profile titleOverride must also sanitize whitespace & newlines cleanly.
        let blankOverrideSession = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat", titleOverride: "   \n  ")
        )
        defer { blankOverrideSession.terminate() }
        #expect(blankOverrideSession.customTitle == nil)
        #expect(!blankOverrideSession.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let multiLineOverrideSession = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat", titleOverride: "  API\nServer  ")
        )
        defer { multiLineOverrideSession.terminate() }
        #expect(multiLineOverrideSession.customTitle == "API Server")
        #expect(multiLineOverrideSession.displayTitle == "API Server")
    }

    // MARK: - 6. Edge-Case Hardening: IME, Middle-Click While Renaming, Inbox Group Rename, Rail & Accessory Geometry

    @Test("Middle-click over active renameField closes tab cleanly without losing otherMouseUp, and drag-off keeps editing intact")
    func middleClickOverActiveRenameField() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .shell(workingDirectory: "/tmp/alpha")) as! LayerTestSession
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/beta")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        rowA.beginInlineRename()
        rowA.renameTextField.stringValue = "In Progress"
        window.contentView?.layoutSubtreeIfNeeded()

        // Verify renameField sits padded horizontally and vertically centered inside renameContainerView.
        #expect(rowA.renameTextField.alignmentRect(forFrame: rowA.renameTextField.frame).minX == 5)
        #expect(rowA.renameTextField.frame.minX >= 3)
        #expect(rowA.renameTextField.frame.minY > 0)
        #expect(rowA.renameTextField.frame.maxY < rowA.renameContainerViewForTesting.bounds.height)
        #expect(rowA.renameContainerViewForTesting.isHidden == false)

        let fieldCenterInRow = rowA.convert(
            NSPoint(x: rowA.renameTextField.bounds.midX, y: rowA.renameTextField.bounds.midY),
            from: rowA.renameTextField
        )
        let hitView = try #require(window.contentView?.hitTest(rowA.convert(fieldCenterInRow, to: window.contentView)))
        #expect(hitView is NSTextView)

        // 1. Middle-click down over active field editor, then drag OFF and release -> cancels close AND preserves typing!
        let outsidePt = NSPoint(x: rowA.bounds.maxX + 40, y: rowA.bounds.maxY + 40)
        hitView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: fieldCenterInRow, buttonNumber: 2))
        hitView.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: rowA, localPoint: outsidePt, buttonNumber: 2))
        hitView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowA, localPoint: outsidePt, buttonNumber: 2))
        #expect(store.sessions.count == 2)
        #expect(rowA.isEditingTitleForTesting == true)
        #expect(rowA.renameTextField.stringValue == "In Progress")

        // 2. Genuine middle-click down + up over active field editor -> closes tab cleanly!
        hitView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: fieldCenterInRow, buttonNumber: 2))
        hitView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowA, localPoint: fieldCenterInRow, buttonNumber: 2))
        #expect(store.sessions.map(\.id) == [tabB.id])
        #expect(tabA.terminateCallCount == 1)
    }

    @Test("Inline rename respects CJK/IME marked text, hides collapsed group status dot, commits without collapsing header, and handles Inbox Rename Group fallback")
    func inlineRenameIMEAndGroupHeaderInteractions() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/my folder ")) as! LayerTestSession
        tabA.resolvedWorkingDirectory = "/tmp/my folder "
        tabA.status = .waitingInput
        let group = try #require(store.createGroup(name: "Layer 1", color: .lightBlue, tabIDs: [tabA.id]))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        // 1. Copy Working Folder Path preserves legitimate trailing spaces in macOS APFS paths.
        var copiedPath: String?
        controller.copyToPasteboardForTesting = { copiedPath = $0 }
        controller.copyWorkingDirectory(forTabID: tabA.id)
        #expect(copiedPath == "/tmp/my folder ")

        // 2. IME marked text on TabRowView: Return & Escape must NOT prematurely commit/cancel inline rename.
        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        rowA.beginInlineRename()
        let tabEditor = try #require(rowA.renameTextField.currentEditor() as? NSTextView)
        tabEditor.setMarkedText(
            "zhongwen",
            selectedRange: NSRange(location: 8, length: 0),
            replacementRange: NSRange(location: 0, length: tabEditor.string.utf16.count)
        )
        #expect(tabEditor.hasMarkedText() == true)
        #expect(rowA.control(rowA.renameTextField, textView: tabEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(rowA.control(rowA.renameTextField, textView: tabEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == false)
        #expect(rowA.isEditingTitleForTesting == true)
        tabEditor.unmarkText()
        rowA.finishInlineRename(commit: false)

        // 3. IME marked text on TabGroupHeaderView + clicking header outside rename box commits WITHOUT collapsing!
        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])
        header.beginInlineRename()
        let groupEditor = try #require(header.renameTextField.currentEditor() as? NSTextView)
        groupEditor.setMarkedText(
            "tuceng",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: 0, length: groupEditor.string.utf16.count)
        )
        #expect(header.control(header.renameTextField, textView: groupEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(header.isEditingTitleForTesting == true)
        groupEditor.unmarkText()
        header.renameTextField.stringValue = "Vector Layer"

        let chevronPt = NSPoint(x: 10, y: header.bounds.midY)
        header.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: header, localPoint: chevronPt, buttonNumber: 0))
        header.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: header, localPoint: chevronPt, buttonNumber: 0))
        #expect(store.groups.first?.name == "Vector Layer")
        #expect(store.groups.first?.isCollapsed == false)

        // 4. Renaming a COLLAPSED group header hides collapsedStatusDot so it never overlaps renameField!
        store.setGroupCollapsed(id: group.id, collapsed: true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(header.collapsedStatusDotView.isHidden == false)
        header.beginInlineRename()
        #expect(header.collapsedStatusDotView.isHidden == true)
        header.finishInlineRename(commit: false)
        #expect(header.collapsedStatusDotView.isHidden == false)

        // 5. Rename Group… from a tab's context menu while in Inbox mode uses fallback dialog cleanly!
        var fallbackRenamePrompted: String?
        controller.renameGroupPromptHandlerForTesting = { currentName in
            fallbackRenamePrompted = currentName
            return "Inbox Renamed Layer"
        }
        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()
        let inboxRowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let inboxGroupMenu = try #require(inboxRowA.makeContextMenu().items.first { $0.title == "Group" }?.submenu)
        let renameGroupItem = try #require(inboxGroupMenu.items.first { $0.title == "Rename Group…" })
        triggerMenuItem(renameGroupItem)
        #expect(fallbackRenamePrompted == "Vector Layer")
        #expect(store.groups.first?.name == "Inbox Renamed Layer")
        controller.railView.setInboxMode(false)
        store.setGroupCollapsed(id: group.id, collapsed: false)
        window.contentView?.layoutSubtreeIfNeeded()

        // 6. Collapsing the sidebar while inline-renaming commits & exits rename cleanly.
        let activeRowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        activeRowA.beginInlineRename()
        activeRowA.renameTextField.stringValue = "Committed On Hide"
        controller.toggleSidebar(nil)
        #expect(activeRowA.isEditingTitleForTesting == false)
        #expect(store.displayTitle(for: tabA) == "Committed On Hide")
        controller.toggleSidebar(nil)
    }

    @Test("Illustrator layer rails maintain uniform 3pt width without colliding with rounded active pills, and NewLayerGroupAccessoryView aligns edge-to-edge")
    func uniformIllustratorRailAndAccessoryLayout() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/a")) as! LayerTestSession
        tabA.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/b")) as! LayerTestSession
        let group = try #require(store.createGroup(name: "Layer 1", color: .cyan, tabIDs: [tabA.id, tabB.id]))
        store.setTag(TabTag(color: .magenta), forTab: tabA.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])
        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let rowB = try #require(controller.railView.rowViewsForTesting[tabB.id])
        let subRow = try #require(controller.railView.subagentRowViewForTesting(tabID: tabA.id, subagentID: "sub-1"))

        // Uniform 3.0pt outer vector layer rail across Header -> Tagged Tab -> Subagent -> Untagged Tab!
        #expect(header.colorBarViewForTesting.frame.minX == 2)
        #expect(header.colorBarViewForTesting.frame.width == 3)
        #expect(rowA.groupRailBarView.frame.minX == 2)
        #expect(rowA.groupRailBarView.frame.width == 3)
        #expect(subRow.groupRailBarView.frame.minX == 2)
        #expect(subRow.groupRailBarView.frame.width == 3)
        #expect(rowB.groupRailBarView.frame.minX == 2)
        #expect(rowB.groupRailBarView.frame.width == 3)

        // Active/hover pill backgrounds sit strictly to the right of the outer layer rail (zero corner poke-out!).
        #expect(header.pillBackgroundViewForTesting.frame.minX > header.colorBarViewForTesting.frame.maxX)
        #expect(rowA.pillBackgroundViewForTesting.frame.minX > rowA.groupRailBarView.frame.maxX)
        #expect(subRow.pillBackgroundViewForTesting.frame.minX > subRow.groupRailBarView.frame.maxX)
        #expect(rowB.pillBackgroundViewForTesting.frame.minX > rowB.groupRailBarView.frame.maxX)

        // NewLayerGroupAccessoryView swatches align edge-to-edge with the 280pt nameField inside NSAlert!
        let accessory = NewLayerGroupAccessoryView(defaultName: "Layer 2", defaultColor: .red, isDark: true)
        let alert = NSAlert()
        alert.messageText = "New Layer Group"
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Create Group")
        alert.addButton(withTitle: "Cancel")
        alert.layout()
        let swatchStack = try #require(accessory.subviews.compactMap { $0 as? NSStackView }.first)
        #expect(swatchStack.arrangedSubviews.count == TabTagColor.allCases.count)
        let firstSwatch = try #require(swatchStack.arrangedSubviews.first)
        let lastSwatch = try #require(swatchStack.arrangedSubviews.last)
        #expect(firstSwatch.frame.minX == 0)
        #expect(lastSwatch.frame.maxX == 280)
    }

    @Test("Control+Click opens context menus across TabRowView, SubagentDisclosureButton, TabGroupHeaderView, and SubagentRowView without firing primary click actions")
    func controlClickAndRightClickDuringRenameEventPaths() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/a")) as! LayerTestSession
        tabA.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/b")) as! LayerTestSession
        let group = try #require(store.createGroup(name: "Layer 1", color: .lightBlue, tabIDs: [tabA.id]))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        // Active tab is tabB; Control+Click on background tabA (including over SubagentDisclosureButton!)
        // must open tabA's menu WITHOUT selecting tabA or collapsing its subagents!
        #expect(store.activeTabID == tabB.id)
        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        var tabMenus: [NSMenu] = []
        rowA.contextMenuPresenterForTesting = { tabMenus.append($0) }

        let disclosure = rowA.subagentDisclosureView
        let disclosureCenter = NSPoint(x: disclosure.bounds.midX, y: disclosure.bounds.midY)
        disclosure.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: disclosure, localPoint: disclosureCenter, buttonNumber: 0, modifiers: [.control]))
        disclosure.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: disclosure, localPoint: disclosureCenter, buttonNumber: 0, modifiers: [.control]))
        #expect(tabMenus.count == 1)
        #expect(store.activeTabID == tabB.id)
        #expect(tabA.isSubagentTreeExpanded == true)

        // Control+Click on TabGroupHeaderView opens group menu WITHOUT collapsing the group!
        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])
        var groupMenus: [NSMenu] = []
        header.contextMenuPresenterForTesting = { groupMenus.append($0) }
        let headerCenter = NSPoint(x: header.bounds.midX, y: header.bounds.midY)
        header.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: header, localPoint: headerCenter, buttonNumber: 0, modifiers: [.control]))
        header.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: header, localPoint: headerCenter, buttonNumber: 0, modifiers: [.control]))
        #expect(groupMenus.count == 1)
        #expect(store.groups.first?.isCollapsed == false)

        // Control+Click on SubagentRowView opens subagent menu WITHOUT selecting subagent/tab!
        let subRow = try #require(controller.railView.subagentRowViewForTesting(tabID: tabA.id, subagentID: "sub-1"))
        var subMenus: [NSMenu] = []
        subRow.contextMenuPresenterForTesting = { subMenus.append($0) }
        let subCenter = NSPoint(x: subRow.bounds.midX, y: subRow.bounds.midY)
        subRow.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: subRow, localPoint: subCenter, buttonNumber: 0, modifiers: [.control]))
        subRow.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: subRow, localPoint: subCenter, buttonNumber: 0, modifiers: [.control]))
        #expect(subMenus.count == 1)
        #expect(store.activeTabID == tabB.id)
        #expect(store.selectedSubagentID == nil)

        // Right-clicking TabRowView while inline-renaming commits the new name BEFORE building the menu,
        // so "Reset Name" is immediately available in the popped-up menu!
        rowA.beginInlineRename()
        rowA.renameTextField.stringValue = "Live Committed Name"
        let leftEdge = NSPoint(x: 4, y: rowA.bounds.midY)
        rowA.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, in: rowA, localPoint: leftEdge, buttonNumber: 1))
        #expect(rowA.isEditingTitleForTesting == false)
        #expect(store.displayTitle(for: tabA) == "Live Committed Name")
        #expect(tabMenus.count == 2)
        #expect(tabMenus[1].items.contains { $0.title == "Reset Name" })
    }

    // MARK: - 7. Unified HoverTrackingView Middle-Click State, First-Mouse & Disabled Terminal Middle-Click Paste

    @Test("HoverTrackingView unifies press/exit/detach state, supports first-mouse middle-click through TabRowView & SubagentDisclosureButton, and commits cross-tab rename only on release")
    func unifiedHoverTrackingMiddleClickFirstMouseAndLifecycle() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .shell(workingDirectory: "/tmp/alpha")) as! LayerTestSession
        tabA.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/beta")) as! LayerTestSession
        let tabC = store.createTab(profile: .shell(workingDirectory: "/tmp/gamma")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let rowB = try #require(controller.railView.rowViewsForTesting[tabB.id])
        let rowC = try #require(controller.railView.rowViewsForTesting[tabC.id])
        let disclosure = rowA.subagentDisclosureView

        // 1. hitTest routes non-interactive labels/pill to TabRowView itself, and disclosure pill to SubagentDisclosureButton.
        let titlePointInContent = rowA.convert(
            NSPoint(x: rowA.titleTextField.frame.midX, y: rowA.titleTextField.frame.midY),
            to: window.contentView
        )
        #expect(window.contentView?.hitTest(titlePointInContent) === rowA)

        let disclosurePointInContent = rowA.convert(
            NSPoint(x: disclosure.frame.midX, y: disclosure.frame.midY),
            to: window.contentView
        )
        #expect(window.contentView?.hitTest(disclosurePointInContent) === disclosure)

        // 2. acceptsFirstMouse allows inactive-window middle-click on both TabRowView and its SubagentDisclosureButton,
        //    while rejecting left-click, side buttons, and views without onMiddleAction!
        let rowCenter = NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)
        let middleDown = try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: rowCenter, buttonNumber: 2)
        let sideDown = try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: rowCenter, buttonNumber: 3)
        let leftDown = try makeMouseEvent(type: .leftMouseDown, in: rowA, localPoint: rowCenter, buttonNumber: 0)

        #expect(rowA.acceptsFirstMouse(for: middleDown) == true)
        #expect(disclosure.acceptsFirstMouse(for: middleDown) == true)
        #expect(rowA.acceptsFirstMouse(for: sideDown) == false)
        #expect(rowA.acceptsFirstMouse(for: leftDown) == false)
        #expect(disclosure.acceptsFirstMouse(for: leftDown) == false)
        #expect(rowA.acceptsFirstMouse(for: nil) == false)

        let nonClosingRow = TabRowView(tabID: UUID(), theme: ThemeManager.shared.activeTheme, onSelect: { _ in })
        #expect(nonClosingRow.acceptsFirstMouse(for: middleDown) == false)

        // 3. mouseExited (e.g. window blur / focus loss) clears pressed state symmetrically so stray release won't close!
        let rowBCenter = NSPoint(x: rowB.bounds.midX, y: rowB.bounds.midY)
        let outsideRowB = NSPoint(x: rowB.bounds.maxX + 40, y: rowB.bounds.maxY + 40)
        rowB.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(rowB.isPressed == true)
        rowB.mouseExited(with: try makeEnterExitEvent(type: .mouseExited, in: rowB, localPoint: outsideRowB))
        #expect(rowB.isPressed == false)
        #expect(rowB.isHovered == false)
        rowB.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(store.sessions.count == 3)
        #expect(tabB.terminateCallCount == 0)

        // 4. Dragging OFF and then dragging BACK IN restores isPressed and closes on release inside!
        rowB.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(rowB.isPressed == true)
        rowB.mouseExited(with: try makeEnterExitEvent(type: .mouseExited, in: rowB, localPoint: outsideRowB))
        rowB.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: rowB, localPoint: outsideRowB, buttonNumber: 2))
        #expect(rowB.isPressed == false)
        rowB.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(rowB.isPressed == true)
        rowB.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(rowB.isPressed == false)
        #expect(tabB.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [tabA.id, tabC.id])

        // 5. Middle-click on Tab C while Tab A is being renamed:
        //    - Drag-off on Tab C preserves Tab A's active editing;
        //    - Confirmed release on Tab C commits Tab A's rename AND closes Tab C!
        rowA.beginInlineRename()
        rowA.renameTextField.stringValue = "Renamed Alpha"
        let rowCCenter = NSPoint(x: rowC.bounds.midX, y: rowC.bounds.midY)
        let outsideRowC = NSPoint(x: rowC.bounds.maxX + 40, y: rowC.bounds.maxY + 40)

        rowC.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowC, localPoint: rowCCenter, buttonNumber: 2))
        rowC.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: rowC, localPoint: outsideRowC, buttonNumber: 2))
        rowC.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowC, localPoint: outsideRowC, buttonNumber: 2))
        #expect(rowA.isEditingTitleForTesting == true)
        #expect(rowA.renameTextField.stringValue == "Renamed Alpha")
        #expect(tabC.terminateCallCount == 0)

        rowC.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowC, localPoint: rowCCenter, buttonNumber: 2))
        rowC.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowC, localPoint: rowCCenter, buttonNumber: 2))
        #expect(rowA.isEditingTitleForTesting == false)
        #expect(store.displayTitle(for: tabA) == "Renamed Alpha")
        #expect(tabC.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [tabA.id])

        // 6. Middle-click directly on SubagentDisclosureButton bubbles to TabRowView, inherits
        //    close confirmation for the running subagent, and closes tab WITHOUT toggling subagents!
        let tabD = store.createTab(profile: .shell(workingDirectory: "/tmp/delta")) as! LayerTestSession
        window.contentView?.layoutSubtreeIfNeeded()
        var disclosureClosePrompts = 0
        controller.closeConfirmationHandlerForTesting = { _, _, _ in
            disclosureClosePrompts += 1
            return true
        }
        #expect(tabA.isSubagentTreeExpanded == true)
        let disclosureCenter = NSPoint(x: disclosure.bounds.midX, y: disclosure.bounds.midY)
        disclosure.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: disclosure, localPoint: disclosureCenter, buttonNumber: 2))
        #expect(rowA.isPressed == true)
        disclosure.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: disclosure, localPoint: disclosureCenter, buttonNumber: 2))
        #expect(disclosureClosePrompts == 1)
        #expect(tabA.isSubagentTreeExpanded == true)
        #expect(tabA.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [tabD.id])

        // 7. Standalone HoverTrackingView resets press cleanly on detach and when isInteractive flips false mid-press.
        var middleCount = 0
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let trackingView = HoverTrackingView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        trackingView.onMiddleAction = { middleCount += 1 }
        hostWindow.contentView?.addSubview(trackingView)

        let pt = NSPoint(x: 50, y: 15)
        trackingView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: trackingView, localPoint: pt, buttonNumber: 2))
        #expect(trackingView.isPressed == true)
        trackingView.removeFromSuperview()
        #expect(trackingView.isPressed == false)
        #expect(trackingView.isHovered == false)
        hostWindow.contentView?.addSubview(trackingView)
        trackingView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: trackingView, localPoint: pt, buttonNumber: 2))
        #expect(middleCount == 0)

        trackingView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: trackingView, localPoint: pt, buttonNumber: 2))
        #expect(trackingView.isPressed == true)
        trackingView.isInteractive = false
        #expect(trackingView.isPressed == false)
        trackingView.isInteractive = true
        trackingView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: trackingView, localPoint: pt, buttonNumber: 2))
        #expect(middleCount == 0)
    }

    @Test("MewtyTerminalView disables middle-click paste without stealing focus and forwards side mouse buttons cleanly")
    func terminalViewDisablesMiddleClickPaste() throws {
        final class ResponderSpyView: NSView {
            var receivedButtons: [(NSEvent.EventType, Int)] = []

            override func otherMouseDown(with event: NSEvent) {
                receivedButtons.append((event.type, event.buttonNumber))
            }

            override func otherMouseDragged(with event: NSEvent) {
                receivedButtons.append((event.type, event.buttonNumber))
            }

            override func otherMouseUp(with event: NSEvent) {
                receivedButtons.append((event.type, event.buttonNumber))
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let spy = ResponderSpyView(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        let terminalView = MewtyTerminalView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
        let siblingField = NSTextField(frame: NSRect(x: 0, y: 250, width: 200, height: 24))
        spy.addSubview(terminalView)
        spy.addSubview(siblingField)
        window.contentView = spy
        #expect(window.makeFirstResponder(siblingField) == true)
        let initialResponder = window.firstResponder

        let center = NSPoint(x: terminalView.bounds.midX, y: terminalView.bounds.midY)

        // 1. Middle click (button 2) is completely consumed — never invokes AppTerminalView.otherMouse*
        //    (so no GHOSTTY_MOUSE_MIDDLE paste and no firstResponder steal).
        terminalView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: terminalView, localPoint: center, buttonNumber: 2))
        terminalView.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: terminalView, localPoint: center, buttonNumber: 2))
        terminalView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: terminalView, localPoint: center, buttonNumber: 2))
        #expect(spy.receivedButtons.isEmpty)
        #expect(window.firstResponder === initialResponder)

        // 2. Non-middle buttons (side button 3) bypass AppTerminalView's GHOSTTY_MOUSE_MIDDLE mapping
        //    and forward cleanly up the responder chain without stealing focus.
        terminalView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: terminalView, localPoint: center, buttonNumber: 3))
        terminalView.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: terminalView, localPoint: center, buttonNumber: 3))
        terminalView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: terminalView, localPoint: center, buttonNumber: 3))
        #expect(spy.receivedButtons.count == 3)
        #expect(spy.receivedButtons.allSatisfy { $0.1 == 3 })
        #expect(window.firstResponder === initialResponder)
    }

    @Test("HoverTrackingView & TabRowView harden button chording, right-click cancellation, subclass middle hooks, rename focus/first-mouse, inactive hover, and collapse/Inbox interrupts")
    func middleClickChordingRightClickRenameAndInactiveHardening() throws {
        final class SubclassMiddleView: HoverTrackingView {
            var middleCalls = 0
            override var handlesMiddleClick: Bool { true }
            override func performMiddleAction() {
                middleCalls += 1
            }
        }

        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .shell(workingDirectory: "/tmp/alpha")) as! LayerTestSession
        tabA.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/beta")) as! LayerTestSession
        let tabC = store.createTab(profile: .shell(workingDirectory: "/tmp/gamma")) as! LayerTestSession
        let group = try #require(store.createGroup(name: "Layer 1", color: .lightBlue, tabIDs: [tabB.id]))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let rowB = try #require(controller.railView.rowViewsForTesting[tabB.id])
        let rowC = try #require(controller.railView.rowViewsForTesting[tabC.id])
        let disclosure = rowA.subagentDisclosureView
        let rowACenter = NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)
        let rowBCenter = NSPoint(x: rowB.bounds.midX, y: rowB.bounds.midY)
        let disclosureCenter = NSPoint(x: disclosure.bounds.midX, y: disclosure.bounds.midY)
        let outsideRowA = NSPoint(x: rowA.bounds.maxX + 40, y: rowA.bounds.maxY + 40)

        // 1A. Left+Middle chord on an IDLE shell tab must NOT close the tab; releasing left still selects it.
        #expect(store.activeTabID == tabC.id)
        rowB.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: rowB, localPoint: rowBCenter, buttonNumber: 0))
        rowB.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        rowB.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(tabB.terminateCallCount == 0)
        #expect(store.sessions.count == 3)
        rowB.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: rowB, localPoint: rowBCenter, buttonNumber: 0))
        #expect(store.activeTabID == tabB.id)

        // 1B. Middle+Left chord on TabRowView must NOT switch tabs or commit another tab's active rename.
        rowC.beginInlineRename()
        rowC.renameTextField.stringValue = "Still Editing C"
        rowA.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: rowACenter, buttonNumber: 2))
        rowA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: rowA, localPoint: rowACenter, buttonNumber: 0))
        rowA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: rowA, localPoint: rowACenter, buttonNumber: 0))
        #expect(store.activeTabID == tabB.id)
        #expect(rowC.isEditingTitleForTesting == true)
        rowA.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        rowA.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        rowC.finishInlineRename(commit: false)

        // 1C. Left on SubagentDisclosureButton + Middle chord must NOT bubble to press or close TabRowView.
        var confirmCalled = false
        controller.closeConfirmationHandlerForTesting = { _, _, _ in
            confirmCalled = true
            return true
        }
        disclosure.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: disclosure, localPoint: disclosureCenter, buttonNumber: 0))
        disclosure.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: disclosure, localPoint: disclosureCenter, buttonNumber: 2))
        #expect(rowA.isPressed == false)
        disclosure.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: disclosure, localPoint: disclosureCenter, buttonNumber: 2))
        #expect(confirmCalled == false)
        #expect(tabA.terminateCallCount == 0)
        disclosure.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: disclosure, localPoint: outsideRowA, buttonNumber: 0))

        // 2. Right-click while holding middle/left press clears isPressed BEFORE menu opens
        //    and prevents subsequent release from closing or firing action.
        var pressedDuringMenu: Bool?
        rowB.contextMenuPresenterForTesting = { _ in
            pressedDuringMenu = rowB.isPressed
        }
        rowB.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(rowB.isPressed == true)
        rowB.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, in: rowB, localPoint: rowBCenter, buttonNumber: 1))
        #expect(pressedDuringMenu == false)
        rowB.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(tabB.terminateCallCount == 0)

        // Base HoverTrackingView, TabGroupHeaderView, SubagentRowView, and IconButton rightMouseDown also cancel active press.
        var basePrimaryCount = 0
        let baseView = HoverTrackingView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        baseView.onAction = { basePrimaryCount += 1 }
        window.contentView?.addSubview(baseView)
        let baseCenter = NSPoint(x: 50, y: 15)
        baseView.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: baseView, localPoint: baseCenter, buttonNumber: 0))
        #expect(baseView.isPressed == true)
        baseView.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, in: baseView, localPoint: baseCenter, buttonNumber: 1))
        #expect(baseView.isPressed == false)
        baseView.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: baseView, localPoint: baseCenter, buttonNumber: 0))
        #expect(basePrimaryCount == 0)
        baseView.removeFromSuperview()

        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])
        var headerPressedDuringMenu: Bool?
        header.contextMenuPresenterForTesting = { _ in headerPressedDuringMenu = header.isPressed }
        let headerCenter = NSPoint(x: header.bounds.midX, y: header.bounds.midY)
        header.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: header, localPoint: headerCenter, buttonNumber: 0))
        header.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, in: header, localPoint: headerCenter, buttonNumber: 1))
        #expect(headerPressedDuringMenu == false)
        header.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: header, localPoint: headerCenter, buttonNumber: 0))
        #expect(store.groups.first?.isCollapsed == false)

        let subRow = try #require(controller.railView.subagentRowViewForTesting(tabID: tabA.id, subagentID: "sub-1"))
        var subPressedDuringMenu: Bool?
        subRow.contextMenuPresenterForTesting = { _ in subPressedDuringMenu = subRow.isPressed }
        let subCenter = NSPoint(x: subRow.bounds.midX, y: subRow.bounds.midY)
        subRow.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: subRow, localPoint: subCenter, buttonNumber: 0))
        subRow.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, in: subRow, localPoint: subCenter, buttonNumber: 1))
        #expect(subPressedDuringMenu == false)
        subRow.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: subRow, localPoint: subCenter, buttonNumber: 0))
        #expect(store.selectedSubagentID == nil)

        // 3. Left-click outside renameField on background renaming TabRowView commits WITHOUT switching active tab.
        store.selectTab(id: tabB.id)
        window.contentView?.layoutSubtreeIfNeeded()
        rowA.beginInlineRename()
        rowA.renameTextField.stringValue = "Renamed Without Switch"
        let dotPt = NSPoint(x: 8, y: rowA.bounds.midY)
        rowA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: rowA, localPoint: dotPt, buttonNumber: 0))
        rowA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: rowA, localPoint: dotPt, buttonNumber: 0))
        #expect(rowA.isEditingTitleForTesting == false)
        #expect(store.displayTitle(for: tabA) == "Renamed Without Switch")
        #expect(store.activeTabID == tabB.id)

        // 4. Subclass overriding handlesMiddleClick + performMiddleAction() works without assigning onMiddleAction.
        let subMiddle = SubclassMiddleView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        window.contentView?.addSubview(subMiddle)
        let subPt = NSPoint(x: 50, y: 15)
        let subMiddleDown = try makeMouseEvent(type: .otherMouseDown, in: subMiddle, localPoint: subPt, buttonNumber: 2)
        #expect(subMiddle.acceptsFirstMouse(for: subMiddleDown) == true)
        subMiddle.otherMouseDown(with: subMiddleDown)
        subMiddle.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: subMiddle, localPoint: subPt, buttonNumber: 2))
        #expect(subMiddle.middleCalls == 1)
        subMiddle.removeFromSuperview()

        // 5. Real NSApplication.shared.sendEvent dispatch on a visible, non-key NSWindow (offscreen):
        //    verifies first-mouse middle-click on TabRowView, SubagentDisclosureButton, rename padding,
        //    AND active renameField (NSTextView) through real AppKit hitTest + acceptsFirstMouse!
        let origOrigin = window.frame.origin
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.setFrameOrigin(origOrigin)
        }
        #expect(window.isVisible == true)
        #expect(window.isKeyWindow == false)

        // 5A. Non-key window middle-click on TabRowView hits rowA and tracks press + drag-off cancel.
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: rowACenter, buttonNumber: 2))
        #expect(rowA.isPressed == true)
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseDragged, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        #expect(rowA.isPressed == false)
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseUp, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        #expect(tabA.terminateCallCount == 0)

        // 5B. Non-key window middle-click on SubagentDisclosureButton routes via acceptsFirstMouse + bubbles to TabRowView.
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseDown, in: disclosure, localPoint: disclosureCenter, buttonNumber: 2))
        #expect(rowA.isPressed == true)
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseDragged, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseUp, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        #expect(rowA.isPressed == false)

        // 5C. Rename container padding routes to TabRowView and accepts first-mouse middle-click,
        //     AND real NSApp.sendEvent middle-click directly over active renameField (NSTextView)
        //     also routes to TabRowView in a non-key window without disturbing editing on drag-off!
        rowA.beginInlineRename()
        rowA.renameTextField.stringValue = "NonKey Rename"
        window.contentView?.layoutSubtreeIfNeeded()
        let padPtInRow = rowA.convert(NSPoint(x: 1, y: rowA.renameContainerViewForTesting.bounds.midY), from: rowA.renameContainerViewForTesting)
        let padHit = try #require(window.contentView?.hitTest(rowA.convert(padPtInRow, to: window.contentView)))
        let middleDownAtPad = try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: padPtInRow, buttonNumber: 2)
        #expect(padHit === rowA)
        #expect(padHit.acceptsFirstMouse(for: middleDownAtPad) == true)

        let fieldPtInRow = rowA.convert(
            NSPoint(x: rowA.renameTextField.bounds.midX, y: rowA.renameTextField.bounds.midY),
            from: rowA.renameTextField
        )
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: fieldPtInRow, buttonNumber: 2))
        #expect(rowA.isPressed == true)
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseDragged, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        #expect(rowA.isPressed == false)
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseUp, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        #expect(rowA.isEditingTitleForTesting == true)
        #expect(rowA.renameTextField.stringValue == "NonKey Rename")
        rowA.finishInlineRename(commit: false)

        // 6. Inactive-window endPress never leaves phantom isHovered == true,
        //    and updateTrackingAreas clears isPressed even when isHovered was already false.
        let inactiveView = HoverTrackingView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        var inactiveMiddleCount = 0
        inactiveView.onMiddleAction = { inactiveMiddleCount += 1 }
        window.contentView?.addSubview(inactiveView)
        let pt = NSPoint(x: 50, y: 15)
        inactiveView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: inactiveView, localPoint: pt, buttonNumber: 2))
        #expect(inactiveView.isHovered == false)
        #expect(inactiveView.isPressed == true)
        inactiveView.updateTrackingAreas()
        #expect(inactiveView.isPressed == false)
        inactiveView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: inactiveView, localPoint: pt, buttonNumber: 2))
        #expect(inactiveMiddleCount == 0)

        inactiveView.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: inactiveView, localPoint: pt, buttonNumber: 2))
        inactiveView.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: inactiveView, localPoint: pt, buttonNumber: 2))
        #expect(inactiveMiddleCount == 1)
        #expect(inactiveView.isHovered == false)
        inactiveView.removeFromSuperview()

        // 7. Collapsing a group or switching to Inbox mode mid-press resets pressed state cleanly.
        rowB.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(rowB.isPressed == true)
        store.setGroupCollapsed(id: group.id, collapsed: true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(rowB.isPressed == false)
        rowB.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowB, localPoint: rowBCenter, buttonNumber: 2))
        #expect(tabB.terminateCallCount == 0)

        store.setGroupCollapsed(id: group.id, collapsed: false)
        window.contentView?.layoutSubtreeIfNeeded()
        let rowCAgain = try #require(controller.railView.rowViewsForTesting[tabC.id])
        let rowCCenter = NSPoint(x: rowCAgain.bounds.midX, y: rowCAgain.bounds.midY)
        rowCAgain.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowCAgain, localPoint: rowCCenter, buttonNumber: 2))
        #expect(rowCAgain.isPressed == true)
        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(rowCAgain.isPressed == false)
        rowCAgain.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowCAgain, localPoint: rowCCenter, buttonNumber: 2))
        #expect(tabC.terminateCallCount == 0)
    }

    // MARK: - 8. Hover-Revealed Close Button (×) + Retained Middle-Click Close

    @Test("TabRowView hover × swaps in-place with 1-9 badge without layout jitter, respects click boundaries, inherits confirmation, and handles drag-off/re-enter")
    func hoverCloseButtonRevealGeometryBoundariesConfirmationAndDragOff() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let idleShell = store.createTab(profile: .shell(workingDirectory: "/tmp/super-long-repository-name-alpha")) as! LayerTestSession
        idleShell.subagents = [SubagentNode(id: "sub-idle", name: "Explore", status: .idle)]
        let runningClaude = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/beta")) as! LayerTestSession
        let idleCodex = store.createTab(profile: .agent(.codex, workingDirectory: "/tmp/gamma")) as! LayerTestSession
        idleCodex.status = .idle
        let activeShell = store.createTab(profile: .shell(workingDirectory: "/tmp/delta")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        var confirmPrompts: [(title: String, message: String, confirmTitle: String)] = []
        var shouldConfirmClose = false
        controller.closeConfirmationHandlerForTesting = { title, message, confirmTitle in
            confirmPrompts.append((title, message, confirmTitle))
            return shouldConfirmClose
        }

        store.renameTab(id: runningClaude.id, title: "Deploy Pipeline")
        window.contentView?.layoutSubtreeIfNeeded()

        let rowIdle = try #require(controller.railView.rowViewsForTesting[idleShell.id])
        let closeBtn = rowIdle.closeButtonView
        let disclosure = rowIdle.subagentDisclosureView
        let indexField = rowIdle.indexTextField
        let titleField = rowIdle.titleTextField

        // 1. At rest (not hovered): × is hidden, 1-9 badge is visible, and hitTest over × slot hits TabRowView (never closes!).
        #expect(rowIdle.isHovered == false)
        #expect(closeBtn.isHidden == true)
        #expect(indexField.isHidden == false)
        #expect(indexField.stringValue == "1")
        #expect(closeBtn.isAccessibilityElement() == false)
        #expect(closeBtn.accessibilityPerformPress() == false)

        let titleFrameBefore = titleField.frame
        let disclosureFrameBefore = disclosure.frame
        let closeCenterInRow = NSPoint(x: closeBtn.frame.midX, y: closeBtn.frame.midY)
        let closeCenterInContent = rowIdle.convert(closeCenterInRow, to: window.contentView)
        #expect(window.contentView?.hitTest(closeCenterInContent) === rowIdle)

        // 2. On hover: × swaps in-place over the exact rightmost slot with ZERO layout jitter and ZERO overlap!
        rowIdle.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowIdle, localPoint: NSPoint(x: rowIdle.bounds.midX, y: rowIdle.bounds.midY)))
        window.contentView?.layoutSubtreeIfNeeded()

        #expect(closeBtn.isHidden == false)
        #expect(indexField.isHidden == true)
        #expect(closeBtn.frame.width == 18)
        #expect(closeBtn.frame.height == 18)
        #expect(closeBtn.frame.maxX == rowIdle.bounds.maxX - 4)
        #expect(abs(indexField.frame.midX - closeBtn.frame.midX) <= 1.0)
        #expect(titleField.frame == titleFrameBefore)
        #expect(disclosure.frame == disclosureFrameBefore)
        #expect(titleField.frame.maxX < disclosure.frame.minX)
        #expect(disclosure.frame.maxX < closeBtn.frame.minX)
        #expect(!titleField.frame.intersects(closeBtn.frame))
        #expect(!disclosure.frame.intersects(closeBtn.frame))
        #expect(closeBtn.isAccessibilityElement() == true)

        // Toggle showTabShortcutNumbers off -> still zero jitter and zero overlap when badge is empty!
        settings.update { $0.showTabShortcutNumbers = false }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(indexField.stringValue == "")
        #expect(titleField.frame == titleFrameBefore)
        #expect(disclosure.frame == disclosureFrameBefore)
        #expect(disclosure.frame.maxX < closeBtn.frame.minX)
        settings.update { $0.showTabShortcutNumbers = true }
        window.contentView?.layoutSubtreeIfNeeded()

        // 3. Strict click boundaries while hovered:
        //    - Center of × -> closeButton
        //    - Center of disclosure -> subagentDisclosureView
        //    - 4pt gap between disclosure and × -> TabRowView (selects, never closes)
        //    - 4pt right margin & top/bottom padding around × -> TabRowView (selects, never closes)
        //    - Title area -> TabRowView (selects, never closes)
        #expect(window.contentView?.hitTest(closeCenterInContent) === closeBtn)
        let disclosureCenterInContent = rowIdle.convert(NSPoint(x: disclosure.frame.midX, y: disclosure.frame.midY), to: window.contentView)
        #expect(window.contentView?.hitTest(disclosureCenterInContent) === disclosure)

        let gapPoint = NSPoint(x: (disclosure.frame.maxX + closeBtn.frame.minX) / 2, y: closeBtn.frame.midY)
        #expect(window.contentView?.hitTest(rowIdle.convert(gapPoint, to: window.contentView)) === rowIdle)

        let rightMarginPoint = NSPoint(x: closeBtn.frame.maxX + 1.5, y: closeBtn.frame.midY)
        #expect(window.contentView?.hitTest(rowIdle.convert(rightMarginPoint, to: window.contentView)) === rowIdle)

        let topMarginPoint = NSPoint(x: closeBtn.frame.midX, y: rowIdle.bounds.maxY - 1.5)
        #expect(window.contentView?.hitTest(rowIdle.convert(topMarginPoint, to: window.contentView)) === rowIdle)

        let titlePoint = NSPoint(x: titleField.frame.midX, y: titleField.frame.midY)
        #expect(window.contentView?.hitTest(rowIdle.convert(titlePoint, to: window.contentView)) === rowIdle)

        // 4. Left-clicking row body and dragging onto × + release selects the tab and NEVER closes it!
        #expect(store.activeTabID == activeShell.id)
        rowIdle.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: rowIdle, localPoint: titlePoint, buttonNumber: 0))
        rowIdle.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: rowIdle, localPoint: closeCenterInRow, buttonNumber: 0))
        rowIdle.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: rowIdle, localPoint: closeCenterInRow, buttonNumber: 0))
        #expect(store.activeTabID == idleShell.id)
        #expect(idleShell.terminateCallCount == 0)

        // Switch back to activeShell and re-hover rowIdle (endPress in non-key test window clears hover).
        store.selectTab(id: activeShell.id)
        window.contentView?.layoutSubtreeIfNeeded()
        rowIdle.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowIdle, localPoint: closeCenterInRow))
        #expect(closeBtn.isHidden == false)

        // 5. Dragging OFF × while staying inside row cancels close AND does NOT select tab, keeping × visible!
        let closeLocalCenter = NSPoint(x: closeBtn.bounds.midX, y: closeBtn.bounds.midY)
        let outsideCloseStillInRow = NSPoint(x: -12, y: closeBtn.bounds.midY)
        closeBtn.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeBtn, localPoint: closeLocalCenter, buttonNumber: 0))
        #expect((closeBtn as? HoverTrackingView)?.isPressed == true)
        #expect(rowIdle.isPressed == false)
        closeBtn.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: closeBtn, localPoint: outsideCloseStillInRow, buttonNumber: 0))
        #expect((closeBtn as? HoverTrackingView)?.isPressed == false)
        closeBtn.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeBtn, localPoint: outsideCloseStillInRow, buttonNumber: 0))
        #expect(idleShell.terminateCallCount == 0)
        #expect(store.activeTabID == activeShell.id)
        #expect(closeBtn.isHidden == false)

        // 6. Dragging OFF × completely outside TabRowView (triggering row.mouseExited):
        //    × stays mounted while tracking press; releasing outside hides ×, restores badge, and cancels close!
        let farOutsideRow = NSPoint(x: rowIdle.bounds.maxX + 40, y: rowIdle.bounds.maxY + 40)
        closeBtn.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeBtn, localPoint: closeLocalCenter, buttonNumber: 0))
        rowIdle.mouseExited(with: try makeEnterExitEvent(type: .mouseExited, in: rowIdle, localPoint: farOutsideRow))
        #expect(rowIdle.isHovered == false)
        #expect(closeBtn.isHidden == false)
        closeBtn.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: closeBtn, localPoint: NSPoint(x: 60, y: 60), buttonNumber: 0))
        closeBtn.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeBtn, localPoint: NSPoint(x: 60, y: 60), buttonNumber: 0))
        #expect(idleShell.terminateCallCount == 0)
        #expect(closeBtn.isHidden == true)
        #expect(indexField.isHidden == false)
        #expect(titleField.frame == titleFrameBefore)
        #expect(disclosure.frame == disclosureFrameBefore)

        // 7. Dragging OFF × outside TabRowView and dragging BACK IN + releasing inside × closes the background tab WITHOUT switching active tab!
        rowIdle.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowIdle, localPoint: closeCenterInRow))
        closeBtn.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeBtn, localPoint: closeLocalCenter, buttonNumber: 0))
        rowIdle.mouseExited(with: try makeEnterExitEvent(type: .mouseExited, in: rowIdle, localPoint: farOutsideRow))
        closeBtn.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: closeBtn, localPoint: NSPoint(x: 60, y: 60), buttonNumber: 0))
        #expect((closeBtn as? HoverTrackingView)?.isPressed == false)
        closeBtn.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: closeBtn, localPoint: closeLocalCenter, buttonNumber: 0))
        #expect((closeBtn as? HoverTrackingView)?.isPressed == true)
        closeBtn.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeBtn, localPoint: closeLocalCenter, buttonNumber: 0))
        #expect(confirmPrompts.isEmpty)
        #expect(idleShell.terminateCallCount == 1)
        #expect(store.activeTabID == activeShell.id)
        #expect(store.sessions.map(\.id) == [runningClaude.id, idleCodex.id, activeShell.id])

        // 8. Hover × on background running agent tab inherits close confirmation (with renamed title) without selecting tab!
        let rowClaude = try #require(controller.railView.rowViewsForTesting[runningClaude.id])
        let claudeClose = rowClaude.closeButtonView
        rowClaude.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowClaude, localPoint: NSPoint(x: rowClaude.bounds.midX, y: rowClaude.bounds.midY)))
        let claudeCloseCenter = NSPoint(x: claudeClose.bounds.midX, y: claudeClose.bounds.midY)

        shouldConfirmClose = false
        claudeClose.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: claudeClose, localPoint: claudeCloseCenter, buttonNumber: 0))
        claudeClose.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: claudeClose, localPoint: claudeCloseCenter, buttonNumber: 0))
        #expect(confirmPrompts.count == 1)
        #expect(confirmPrompts[0].title == "Close Active Tab?")
        #expect(confirmPrompts[0].message.contains("Deploy Pipeline"))
        #expect(runningClaude.terminateCallCount == 0)
        #expect(store.activeTabID == activeShell.id)

        shouldConfirmClose = true
        claudeClose.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: claudeClose, localPoint: claudeCloseCenter, buttonNumber: 0))
        claudeClose.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: claudeClose, localPoint: claudeCloseCenter, buttonNumber: 0))
        #expect(confirmPrompts.count == 2)
        #expect(runningClaude.terminateCallCount == 1)
        #expect(store.activeTabID == activeShell.id)
        #expect(store.sessions.map(\.id) == [idleCodex.id, activeShell.id])

        // 9. Hover × honors ignoreIdleAgentsOnClose setting symmetrically with middle-click & ⌘W!
        let rowCodex = try #require(controller.railView.rowViewsForTesting[idleCodex.id])
        let codexClose = rowCodex.closeButtonView
        rowCodex.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowCodex, localPoint: NSPoint(x: rowCodex.bounds.midX, y: rowCodex.bounds.midY)))
        let codexCloseCenter = NSPoint(x: codexClose.bounds.midX, y: codexClose.bounds.midY)

        shouldConfirmClose = false
        codexClose.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: codexClose, localPoint: codexCloseCenter, buttonNumber: 0))
        codexClose.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: codexClose, localPoint: codexCloseCenter, buttonNumber: 0))
        #expect(confirmPrompts.count == 3)
        #expect(idleCodex.terminateCallCount == 0)

        settings.update { $0.ignoreIdleAgentsOnClose = true }
        codexClose.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: codexClose, localPoint: codexCloseCenter, buttonNumber: 0))
        codexClose.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: codexClose, localPoint: codexCloseCenter, buttonNumber: 0))
        #expect(confirmPrompts.count == 3)
        #expect(idleCodex.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [activeShell.id])

        // 10. Non-closing TabRowView (onCloseTab == nil) never reveals × on hover and preserves badge!
        let nonClosingRow = TabRowView(tabID: UUID(), theme: ThemeManager.shared.activeTheme, onSelect: { _ in })
        nonClosingRow.frame = NSRect(x: 0, y: 0, width: 172, height: 28)
        nonClosingRow.layoutSubtreeIfNeeded()
        nonClosingRow.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: nonClosingRow, localPoint: NSPoint(x: 86, y: 14)))
        #expect(nonClosingRow.isHovered == true)
        #expect(nonClosingRow.closeButtonView.isHidden == true)
        #expect(nonClosingRow.indexTextField.isHidden == false)
    }

    @Test("Hover × works across Inbox mode, Grouped mode, Inline Rename, theme switches, and collapse/Inbox interrupts")
    func hoverCloseButtonAcrossInboxGroupedRenameAndThemes() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/frontend")) as! LayerTestSession
        tabA.status = .waitingInput
        tabA.latestNotification = "Approval needed for deploy script"
        tabA.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/backend")) as! LayerTestSession
        let tabC = store.createTab(profile: .shell(workingDirectory: "/tmp/ops")) as! LayerTestSession

        let group = try #require(store.createGroup(name: "Layer 1", color: .cyan, tabIDs: [tabB.id]))
        store.setTag(TabTag(color: .magenta), forTab: tabB.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        var confirmPrompts = 0
        var shouldConfirmClose = false
        controller.closeConfirmationHandlerForTesting = { _, _, _ in
            confirmPrompts += 1
            return shouldConfirmClose
        }

        // 1. Inbox mode (44pt tall card): × aligns with title row, never overlaps subtitle or subagent pill,
        //    clicking below × on subtitle hits TabRowView, and clicking × inherits confirmation without selecting!
        #expect(store.activeTabID == tabC.id)
        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()

        let inboxRowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let inboxCloseA = inboxRowA.closeButtonView
        #expect(inboxRowA.bounds.height == 44)
        #expect(inboxCloseA.isHidden == true)

        inboxRowA.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: inboxRowA, localPoint: NSPoint(x: inboxRowA.bounds.midX, y: inboxRowA.bounds.midY)))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(inboxCloseA.isHidden == false)
        #expect(inboxRowA.indexTextField.isHidden == true)
        #expect(!inboxCloseA.frame.intersects(inboxRowA.titleTextField.frame))
        #expect(!inboxCloseA.frame.intersects(inboxRowA.subtitleTextField.frame))
        #expect(!inboxCloseA.frame.intersects(inboxRowA.subagentDisclosureView.frame))
        #expect(inboxRowA.subagentDisclosureView.frame.maxX < inboxCloseA.frame.minX)

        // Clicking directly underneath × on the subtitle line routes to TabRowView (NOT closeButton)!
        let belowCloseOnSubtitle = NSPoint(x: inboxCloseA.frame.midX, y: inboxRowA.subtitleTextField.frame.midY)
        #expect(window.contentView?.hitTest(inboxRowA.convert(belowCloseOnSubtitle, to: window.contentView)) === inboxRowA)

        // Clicking × in Inbox mode prompts confirmation; Cancel keeps tabA alive and preserves active tabC!
        let inboxCloseCenter = NSPoint(x: inboxCloseA.bounds.midX, y: inboxCloseA.bounds.midY)
        shouldConfirmClose = false
        inboxCloseA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: inboxCloseA, localPoint: inboxCloseCenter, buttonNumber: 0))
        inboxCloseA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: inboxCloseA, localPoint: inboxCloseCenter, buttonNumber: 0))
        #expect(confirmPrompts == 1)
        #expect(tabA.terminateCallCount == 0)
        #expect(store.activeTabID == tabC.id)

        // Leave Inbox mode back to grouped standard layout.
        controller.railView.setInboxMode(false)
        window.contentView?.layoutSubtreeIfNeeded()

        // 2. Inline Rename hides × immediately, blocks hitTest over × slot even if hovered, and restores cleanly on exit!
        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let closeA = rowA.closeButtonView
        rowA.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowA, localPoint: NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)))
        #expect(closeA.isHidden == false)

        rowA.beginInlineRename()
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(closeA.isHidden == true)
        #expect(rowA.indexTextField.isHidden == true)

        // Hovering row again during rename MUST NOT unhide ×!
        rowA.mouseExited(with: try makeEnterExitEvent(type: .mouseExited, in: rowA, localPoint: NSPoint(x: rowA.bounds.maxX + 40, y: 14)))
        rowA.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowA, localPoint: NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)))
        #expect(closeA.isHidden == true)

        // hitTest at ×'s former coordinates during rename never hits closeButton!
        let formerCloseInContent = rowA.convert(NSPoint(x: closeA.frame.midX, y: closeA.frame.midY), to: window.contentView)
        #expect(window.contentView?.hitTest(formerCloseInContent) !== closeA)

        // Finishing inline rename while hovered restores × cleanly; exiting hover restores badge!
        rowA.renameTextField.stringValue = "Renamed Frontend"
        rowA.finishInlineRename(commit: true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(closeA.isHidden == false)
        #expect(rowA.indexTextField.isHidden == true)
        #expect(closeA.accessibilityLabel() == "Close Renamed Frontend")

        rowA.mouseExited(with: try makeEnterExitEvent(type: .mouseExited, in: rowA, localPoint: NSPoint(x: rowA.bounds.maxX + 40, y: 14)))
        #expect(closeA.isHidden == true)
        #expect(rowA.indexTextField.isHidden == false)

        // 3. Clicking × on Tab B while Tab A is being inline-renamed commits Tab A's rename AND closes Tab B (auto-pruning empty group)!
        let rowB = try #require(controller.railView.rowViewsForTesting[tabB.id])
        let closeB = rowB.closeButtonView
        rowB.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowB, localPoint: NSPoint(x: rowB.bounds.midX, y: rowB.bounds.midY)))
        window.contentView?.layoutSubtreeIfNeeded()

        // Verify grouped geometry: × sits strictly inside grouped pillBackgroundView, clear of groupRail & tagStripe!
        #expect(closeB.frame.maxX <= rowB.pillBackgroundViewForTesting.frame.maxX)
        #expect(rowB.groupRailBarView.frame.maxX < rowB.tagStripeBarView.frame.minX)
        #expect(!closeB.frame.intersects(rowB.titleTextField.frame))

        // Collapsing group mid-press on closeB resets press cleanly so stray release does NOT close!
        let closeBCenter = NSPoint(x: closeB.bounds.midX, y: closeB.bounds.midY)
        closeB.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeB, localPoint: closeBCenter, buttonNumber: 0))
        #expect((closeB as? HoverTrackingView)?.isPressed == true)
        store.setGroupCollapsed(id: group.id, collapsed: true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect((closeB as? HoverTrackingView)?.isPressed == false)
        closeB.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeB, localPoint: closeBCenter, buttonNumber: 0))
        #expect(tabB.terminateCallCount == 0)

        store.setGroupCollapsed(id: group.id, collapsed: false)
        window.contentView?.layoutSubtreeIfNeeded()
        let rowBAgain = try #require(controller.railView.rowViewsForTesting[tabB.id])
        let closeBAgain = rowBAgain.closeButtonView
        rowBAgain.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowBAgain, localPoint: NSPoint(x: rowBAgain.bounds.midX, y: rowBAgain.bounds.midY)))

        // Theme switching (dark <-> light) while hovering close button updates pill hover tint cleanly.
        if let lightTheme = ThemeManager.shared.lightThemes.first,
           let darkTheme = ThemeManager.shared.darkThemes.first
        {
            closeBAgain.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: closeBAgain, localPoint: closeBCenter))
            rowBAgain.applyTheme(darkTheme)
            let darkHoverBg = closeBAgain.layer?.backgroundColor
            rowBAgain.applyTheme(lightTheme)
            let lightHoverBg = closeBAgain.layer?.backgroundColor
            #expect(darkHoverBg != nil)
            #expect(lightHoverBg != nil)
            #expect(darkHoverBg != lightHoverBg)
            rowBAgain.applyTheme(darkTheme)
        }

        // Start rename on Tab A, then click × on grouped Tab B -> commits Tab A, closes Tab B, and auto-prunes Layer 1!
        rowA.beginInlineRename()
        rowA.renameTextField.stringValue = "Committed Before Close"
        closeBAgain.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeBAgain, localPoint: closeBCenter, buttonNumber: 0))
        closeBAgain.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeBAgain, localPoint: closeBCenter, buttonNumber: 0))
        #expect(rowA.isEditingTitleForTesting == false)
        #expect(store.displayTitle(for: tabA) == "Committed Before Close")
        #expect(tabB.terminateCallCount == 1)
        #expect(store.groups.isEmpty)
        #expect(store.sessions.map(\.id) == [tabA.id, tabC.id])
    }

    @Test("Hover × cooperates with Control+Click, Right-Click, Middle-Click bubbling, first-mouse rules, and button chording")
    func hoverCloseButtonContextMenuMiddleClickAndChording() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tabA = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/alpha")) as! LayerTestSession
        tabA.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let tabB = store.createTab(profile: .shell(workingDirectory: "/tmp/beta")) as! LayerTestSession
        let tabC = store.createTab(profile: .shell(workingDirectory: "/tmp/gamma")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        var confirmPrompts = 0
        controller.closeConfirmationHandlerForTesting = { _, _, _ in
            confirmPrompts += 1
            return true
        }

        let rowA = try #require(controller.railView.rowViewsForTesting[tabA.id])
        let rowB = try #require(controller.railView.rowViewsForTesting[tabB.id])
        let closeA = rowA.closeButtonView
        let closeB = rowB.closeButtonView
        let disclosureA = rowA.subagentDisclosureView

        rowA.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowA, localPoint: NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)))
        rowB.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowB, localPoint: NSPoint(x: rowB.bounds.midX, y: rowB.bounds.midY)))
        window.contentView?.layoutSubtreeIfNeeded()

        let closeACenter = NSPoint(x: closeA.bounds.midX, y: closeA.bounds.midY)
        let closeBCenter = NSPoint(x: closeB.bounds.midX, y: closeB.bounds.midY)
        let disclosureACenter = NSPoint(x: disclosureA.bounds.midX, y: disclosureA.bounds.midY)

        // 1. Control+Click on closeButton opens TabRowView context menu WITHOUT closing or selecting!
        #expect(store.activeTabID == tabC.id)
        var menusA: [NSMenu] = []
        rowA.contextMenuPresenterForTesting = { menusA.append($0) }
        closeA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 0, modifiers: [.control]))
        closeA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeA, localPoint: closeACenter, buttonNumber: 0, modifiers: [.control]))
        #expect(menusA.count == 1)
        #expect(confirmPrompts == 0)
        #expect(tabA.terminateCallCount == 0)
        #expect(store.activeTabID == tabC.id)

        // 2. Right-click while holding left press on closeButton cancels press BEFORE menu opens and blocks close on release!
        rowA.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowA, localPoint: NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)))
        var closePressedDuringMenu: Bool?
        rowA.contextMenuPresenterForTesting = { _ in
            closePressedDuringMenu = (closeA as? HoverTrackingView)?.isPressed
        }
        closeA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 0))
        #expect((closeA as? HoverTrackingView)?.isPressed == true)
        closeA.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 1))
        #expect(closePressedDuringMenu == false)
        closeA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeA, localPoint: closeACenter, buttonNumber: 0))
        #expect(confirmPrompts == 0)
        #expect(tabA.terminateCallCount == 0)

        // 3. Left + Middle chord on closeButton (both while inside AND while dragged off!) must NOT bubble to middle-close TabRowView!
        rowA.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowA, localPoint: NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)))
        closeA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 0))
        closeA.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 2))
        #expect(rowA.isPressed == false)
        closeA.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: closeA, localPoint: closeACenter, buttonNumber: 2))
        #expect(confirmPrompts == 0)
        #expect(tabA.terminateCallCount == 0)

        // Dragged slightly off closeButton (isPressed == false, isTrackingPress == true) + Middle chord STILL blocked!
        closeA.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: closeA, localPoint: NSPoint(x: -10, y: closeACenter.y), buttonNumber: 0))
        #expect((closeA as? HoverTrackingView)?.isPressed == false)
        #expect((closeA as? HoverTrackingView)?.isTrackingPress == true)
        closeA.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 2))
        #expect(rowA.isPressed == false)
        closeA.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: closeA, localPoint: closeACenter, buttonNumber: 2))
        closeA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeA, localPoint: NSPoint(x: -10, y: closeACenter.y), buttonNumber: 0))
        #expect(confirmPrompts == 0)
        #expect(tabA.terminateCallCount == 0)

        // 4. Middle + Left chord across TabRowView -> closeButton AND SubagentDisclosureButton must NOT trigger child primary actions!
        let rowACenter = NSPoint(x: rowA.bounds.midX, y: rowA.bounds.midY)
        let outsideRowA = NSPoint(x: rowA.bounds.maxX + 40, y: rowA.bounds.maxY + 40)
        rowA.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: rowA, localPoint: rowACenter, buttonNumber: 2))
        #expect(rowA.isTrackingPress == true)

        closeA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 0))
        closeA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeA, localPoint: closeACenter, buttonNumber: 0))
        #expect(confirmPrompts == 0)
        #expect(tabA.terminateCallCount == 0)

        disclosureA.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: disclosureA, localPoint: disclosureACenter, buttonNumber: 0))
        disclosureA.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: disclosureA, localPoint: disclosureACenter, buttonNumber: 0))
        #expect(tabA.isSubagentTreeExpanded == true)

        // Cancel middle drag cleanly.
        rowA.otherMouseDragged(with: try makeMouseEvent(type: .otherMouseDragged, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        rowA.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: rowA, localPoint: outsideRowA, buttonNumber: 2))
        #expect(tabA.terminateCallCount == 0)

        // 5. Right-clicking TabRowView body while closeButton has a dragged-off primary press cancels closeButton press!
        rowB.contextMenuPresenterForTesting = { _ in }
        closeB.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: closeB, localPoint: closeBCenter, buttonNumber: 0))
        closeB.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: closeB, localPoint: NSPoint(x: -10, y: closeBCenter.y), buttonNumber: 0))
        #expect((closeB as? HoverTrackingView)?.isTrackingPress == true)
        rowB.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, in: rowB, localPoint: NSPoint(x: 20, y: rowB.bounds.midY), buttonNumber: 1))
        #expect((closeB as? HoverTrackingView)?.isTrackingPress == false)
        closeB.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: closeB, localPoint: closeBCenter, buttonNumber: 0))
        #expect(tabB.terminateCallCount == 0)

        // 6. acceptsFirstMouse on closeButton: allows middle-click (bubbles to TabRowView), rejects left & side clicks!
        rowB.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: rowB, localPoint: NSPoint(x: rowB.bounds.midX, y: rowB.bounds.midY)))
        let middleDownB = try makeMouseEvent(type: .otherMouseDown, in: closeB, localPoint: closeBCenter, buttonNumber: 2)
        let leftDownB = try makeMouseEvent(type: .leftMouseDown, in: closeB, localPoint: closeBCenter, buttonNumber: 0)
        let sideDownB = try makeMouseEvent(type: .otherMouseDown, in: closeB, localPoint: closeBCenter, buttonNumber: 3)
        #expect(closeB.acceptsFirstMouse(for: middleDownB) == true)
        #expect(closeB.acceptsFirstMouse(for: leftDownB) == false)
        #expect(closeB.acceptsFirstMouse(for: sideDownB) == false)

        // 7. Real NSApplication.shared.sendEvent on a visible offscreen non-key window:
        //    left-click on closeButton is rejected (acceptsFirstMouse == false), while middle-click on closeButton
        //    routes via acceptsFirstMouse + bubbles to TabRowView to close idle tabB!
        let origOrigin = window.frame.origin
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.setFrameOrigin(origOrigin)
        }
        #expect(window.isVisible == true)
        #expect(window.isKeyWindow == false)

        NSApplication.shared.sendEvent(try makeMouseEvent(type: .leftMouseDown, in: closeB, localPoint: closeBCenter, buttonNumber: 0))
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .leftMouseUp, in: closeB, localPoint: closeBCenter, buttonNumber: 0))
        #expect(tabB.terminateCallCount == 0)

        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseDown, in: closeB, localPoint: closeBCenter, buttonNumber: 2))
        #expect(rowB.isPressed == true)
        NSApplication.shared.sendEvent(try makeMouseEvent(type: .otherMouseUp, in: closeB, localPoint: closeBCenter, buttonNumber: 2))
        #expect(tabB.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [tabA.id, tabC.id])

        // 8. Middle-click directly on running tabA's closeButton ALSO bubbles and inherits close confirmation!
        closeA.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: closeA, localPoint: closeACenter, buttonNumber: 2))
        closeA.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: closeA, localPoint: closeACenter, buttonNumber: 2))
        #expect(confirmPrompts == 1)
        #expect(tabA.terminateCallCount == 1)
        #expect(store.sessions.map(\.id) == [tabC.id])
    }

    @Test("Consecutive click-to-close under stationary cursor, scroll clipping, resign-key/deactivation recovery, child-to-parent chording, and tracking-area assumeInside sync")
    func hoverCloseConsecutiveClosesScrollClipResignKeyAndChildChording() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let tab1 = store.createTab(profile: .shell(workingDirectory: "/tmp/one")) as! LayerTestSession
        let tab2 = store.createTab(profile: .shell(workingDirectory: "/tmp/two")) as! LayerTestSession
        let tab3 = store.createTab(profile: .shell(workingDirectory: "/tmp/three")) as! LayerTestSession
        let tab4 = store.createTab(profile: .shell(workingDirectory: "/tmp/four")) as! LayerTestSession
        tab4.subagents = [SubagentNode(id: "sub-4", name: "Explore", status: .idle)]

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        defer { HoverTrackingView.clearCursorOverrideForTesting(for: window) }
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        func ownedTrackingAreas(of view: NSView) -> [NSTrackingArea] {
            view.trackingAreas.filter { ($0.owner as AnyObject?) === view }
        }

        // 1. At rest (unhovered): hidden closeButtons register ZERO self-owned NSTrackingAreas,
        //    and stale mouseEntered events while hidden are ignored!
        let row1 = try #require(controller.railView.rowViewsForTesting[tab1.id])
        let row2 = try #require(controller.railView.rowViewsForTesting[tab2.id])
        let row3 = try #require(controller.railView.rowViewsForTesting[tab3.id])
        let row4 = try #require(controller.railView.rowViewsForTesting[tab4.id])
        let close1 = try #require(row1.closeButtonView as? HoverTrackingView)
        let close2 = try #require(row2.closeButtonView as? HoverTrackingView)
        let close3 = try #require(row3.closeButtonView as? HoverTrackingView)
        let close4 = try #require(row4.closeButtonView as? HoverTrackingView)

        #expect(close1.isHidden == true)
        #expect(ownedTrackingAreas(of: close1).isEmpty == true)
        #expect(ownedTrackingAreas(of: close2).isEmpty == true)
        close1.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: close1, localPoint: NSPoint(x: 9, y: 9)))
        #expect(close1.isHovered == false)

        // 2. Stationary cursor over tab1's ×: unhiding close1 syncs isHovered AND sets .assumeInside!
        //    Clicking × repeatedly WITHOUT moving the cursor closes tab1 -> tab2 -> tab3 cleanly!
        let fixedWindowPoint = close1.convert(NSPoint(x: close1.bounds.midX, y: close1.bounds.midY), to: nil)
        HoverTrackingView.setCursorOverrideForTesting(pointInWindow: fixedWindowPoint, isKeyWindow: true, for: window)

        row1.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: row1, localPoint: NSPoint(x: row1.bounds.midX, y: row1.bounds.midY)))
        #expect(close1.isHidden == false)
        #expect(close1.isHovered == true)
        #expect(ownedTrackingAreas(of: close1).count == 1)
        #expect(ownedTrackingAreas(of: close1).first?.options.contains(.assumeInside) == true)

        // Verify surviving row4 tracking a press is NOT cancelled when tab1 closes!
        let row4Center = NSPoint(x: row4.bounds.midX, y: row4.bounds.midY)
        row4.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: row4, localPoint: row4Center, buttonNumber: 0))
        #expect(row4.isTrackingPress == true)

        // Click 1 at fixedWindowPoint -> hits close1 -> closes tab1!
        let contentView = try #require(window.contentView)
        let fixedContentPoint = contentView.convert(fixedWindowPoint, from: nil)
        let hit1 = try #require(contentView.hitTest(fixedContentPoint))
        #expect(hit1 === close1)
        hit1.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: hit1, localPoint: hit1.convert(fixedWindowPoint, from: nil), buttonNumber: 0))
        hit1.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: hit1, localPoint: hit1.convert(fixedWindowPoint, from: nil), buttonNumber: 0))
        contentView.layoutSubtreeIfNeeded()

        #expect(store.sessions.map(\.id) == [tab2.id, tab3.id, tab4.id])
        #expect(row4.isTrackingPress == true)
        row4.setPressedState(false)

        // WITHOUT moving cursor, tab2 slid up to fixedWindowPoint and IMMEDIATELY revealed × with .assumeInside!
        #expect(row2.isHovered == true)
        #expect(ownedTrackingAreas(of: row2).first?.options.contains(.assumeInside) == true)
        #expect(close2.isHidden == false)
        #expect(close2.isHovered == true)
        #expect(ownedTrackingAreas(of: close2).first?.options.contains(.assumeInside) == true)

        // Click 2 at the EXACT same fixedWindowPoint -> hits close2 -> closes tab2!
        let hit2 = try #require(contentView.hitTest(fixedContentPoint))
        #expect(hit2 === close2)
        hit2.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: hit2, localPoint: hit2.convert(fixedWindowPoint, from: nil), buttonNumber: 0))
        hit2.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: hit2, localPoint: hit2.convert(fixedWindowPoint, from: nil), buttonNumber: 0))
        contentView.layoutSubtreeIfNeeded()

        #expect(store.sessions.map(\.id) == [tab3.id, tab4.id])
        #expect(row3.isHovered == true)
        #expect(close3.isHidden == false)
        #expect(close3.isHovered == true)
        #expect(ownedTrackingAreas(of: close3).first?.options.contains(.assumeInside) == true)

        // Click 3 at the EXACT same fixedWindowPoint -> hits close3 -> closes tab3; tab4 slides up & reveals ×!
        let hit3 = try #require(contentView.hitTest(fixedContentPoint))
        #expect(hit3 === close3)
        hit3.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: hit3, localPoint: hit3.convert(fixedWindowPoint, from: nil), buttonNumber: 0))
        hit3.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: hit3, localPoint: hit3.convert(fixedWindowPoint, from: nil), buttonNumber: 0))
        contentView.layoutSubtreeIfNeeded()

        #expect(store.sessions.map(\.id) == [tab4.id])
        #expect(row4.isHovered == true)
        #expect(close4.isHidden == false)
        #expect(close4.isHovered == true)

        // 3. Window resign-key & app deactivation during held mouse press on close4 and row4:
        //    cancels trackingPress, hides ×, restores badge, and leaves both clickable (never deadlocked)!
        let tab5 = store.createTab(profile: .shell(workingDirectory: "/tmp/five")) as! LayerTestSession
        contentView.layoutSubtreeIfNeeded()
        let row5 = try #require(controller.railView.rowViewsForTesting[tab5.id])
        let close5 = try #require(row5.closeButtonView as? HoverTrackingView)

        let close4Center = NSPoint(x: close4.bounds.midX, y: close4.bounds.midY)
        close4.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: close4, localPoint: close4Center, buttonNumber: 0))
        #expect(close4.isTrackingPress == true)
        #expect(close4.isPressed == true)

        // Simulate Cmd+Tab / sheet: row4 exits and window resigns key WITHOUT delivering mouseUp!
        row4.mouseExited(with: try makeEnterExitEvent(type: .mouseExited, in: row4, localPoint: NSPoint(x: 300, y: 300)))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(close4.isTrackingPress == false)
        #expect(close4.isPressed == false)
        #expect(close4.isHidden == true)
        #expect(ownedTrackingAreas(of: close4).isEmpty == true)
        #expect(row4.indexTextField.isHidden == false)

        // Returning to window: close4 is fully responsive (not deadlocked)!
        row4.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: row4, localPoint: row4Center))
        #expect(close4.isHidden == false)
        close4.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: close4, localPoint: close4Center, buttonNumber: 0))
        #expect(close4.isPressed == true)
        close4.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: close4, localPoint: NSPoint(x: -20, y: 9), buttonNumber: 0))
        #expect(tab4.terminateCallCount == 0)

        // App deactivation while holding primary press on row5 cancels row5.isTrackingPress cleanly!
        let row5Center = NSPoint(x: row5.bounds.midX, y: row5.bounds.midY)
        row5.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: row5, localPoint: row5Center, buttonNumber: 0))
        #expect(row5.isTrackingPress == true)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        #expect(row5.isTrackingPress == false)
        #expect(row5.isPressed == false)

        // 4. Child-to-parent cross-view button chording via realistic dragged hitTest targets:
        //    - Left down on close4 -> drag OFF onto row4 body -> middle click on row4 (and disclosure4) MUST NOT close tab4!
        //    - Left down on disclosure4 -> drag OFF onto row4 body -> middle click on row4 (and close4) MUST NOT close tab4!
        let disclosure4 = try #require(row4.subagentDisclosureView as? HoverTrackingView)
        let disclosure4Center = NSPoint(x: disclosure4.bounds.midX, y: disclosure4.bounds.midY)
        let row4BodyPoint = NSPoint(x: 24, y: row4.bounds.midY)

        row4.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: row4, localPoint: row4BodyPoint))
        close4.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: close4, localPoint: close4Center, buttonNumber: 0))
        close4.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: close4, localPoint: NSPoint(x: -50, y: 9), buttonNumber: 0))
        #expect(close4.isTrackingPress == true)
        #expect(close4.isPressed == false)

        row4.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: row4, localPoint: row4BodyPoint, buttonNumber: 2))
        row4.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: row4, localPoint: row4BodyPoint, buttonNumber: 2))
        disclosure4.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: disclosure4, localPoint: disclosure4Center, buttonNumber: 2))
        disclosure4.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: disclosure4, localPoint: disclosure4Center, buttonNumber: 2))
        #expect(row4.isPressed == false)
        #expect(tab4.terminateCallCount == 0)
        close4.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: close4, localPoint: NSPoint(x: -50, y: 9), buttonNumber: 0))

        disclosure4.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: disclosure4, localPoint: disclosure4Center, buttonNumber: 0))
        disclosure4.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: disclosure4, localPoint: NSPoint(x: -40, y: 9), buttonNumber: 0))
        #expect(disclosure4.isTrackingPress == true)
        row4.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: row4, localPoint: row4BodyPoint, buttonNumber: 2))
        row4.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: row4, localPoint: row4BodyPoint, buttonNumber: 2))
        close4.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: close4, localPoint: close4Center, buttonNumber: 2))
        close4.otherMouseUp(with: try makeMouseEvent(type: .otherMouseUp, in: close4, localPoint: close4Center, buttonNumber: 2))
        #expect(row4.isPressed == false)
        #expect(tab4.terminateCallCount == 0)
        disclosure4.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: disclosure4, localPoint: NSPoint(x: -40, y: 9), buttonNumber: 0))

        // 5. beginInlineRename() clears row's own active press cleanly, and toggleSidebar re-syncs hover on reopen!
        row4.otherMouseDown(with: try makeMouseEvent(type: .otherMouseDown, in: row4, localPoint: row4BodyPoint, buttonNumber: 2))
        #expect(row4.isTrackingPress == true)
        row4.beginInlineRename()
        #expect(row4.isTrackingPress == false)
        #expect(row4.isPressed == false)
        row4.finishInlineRename(commit: false)

        controller.toggleSidebar(nil)
        #expect(row4.isHovered == false)
        #expect(close4.isHidden == true)
        controller.toggleSidebar(nil)
        #expect(row4.isHovered == true)
        #expect(close4.isHidden == false)
        #expect(close4.isHovered == true)

        // 6. NSScrollView scrolling under stationary cursor clips scrolled-off rows via visibleRect
        //    and immediately reveals × on the newly scrolled-in row!
        window.setContentSize(NSSize(width: 680, height: 220))
        var extraTabs: [LayerTestSession] = [tab4, tab5]
        for idx in 6 ... 18 {
            extraTabs.append(store.createTab(profile: .shell(workingDirectory: "/tmp/scroll-\(idx)")) as! LayerTestSession)
        }
        contentView.layoutSubtreeIfNeeded()

        let scrollView = controller.railView.scrollViewForTesting
        let topRow = try #require(controller.railView.rowViewsForTesting[extraTabs[0].id])
        let topClose = try #require(topRow.closeButtonView as? HoverTrackingView)
        let topCloseWindowPt = topClose.convert(NSPoint(x: topClose.bounds.midX, y: topClose.bounds.midY), to: nil)
        HoverTrackingView.setCursorOverrideForTesting(pointInWindow: topCloseWindowPt, isKeyWindow: true, for: window)
        controller.railView.syncHoverStateFromCursor()
        #expect(topRow.isHovered == true)
        #expect(topClose.isHidden == false)

        // Scroll down 120pt so row 0 moves above the clip view (visibleRect does not intersect bounds)
        // and the newly scrolled-in row enters at topCloseWindowPt!
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        #expect(topRow.bounds.intersection(topRow.visibleRect).isEmpty == true)
        #expect(topRow.isHovered == false)
        #expect(topClose.isHidden == true)
        #expect(ownedTrackingAreas(of: topClose).isEmpty == true)

        let newlyHoveredRows = extraTabs.compactMap { controller.railView.rowViewsForTesting[$0.id] }.filter(\.isHovered)
        #expect(newlyHoveredRows.count == 1)
        let scrolledInRow = try #require(newlyHoveredRows.first)
        #expect(scrolledInRow.tabID != topRow.tabID)
        #expect(scrolledInRow.closeButtonView.isHidden == false)
        #expect((scrolledInRow.closeButtonView as? HoverTrackingView)?.isHovered == true)

        // 7. Light theme with dark-accent active pill (white active foreground) uses light hover overlay instead of dark!
        if let baseLight = ThemeManager.shared.lightThemes.first {
            let invertedActiveLight = MewtyTheme(
                metadata: baseLight.metadata,
                terminal: baseLight.terminal,
                chrome: baseLight.chrome,
                semantic: baseLight.semantic,
                tabs: MewtyTheme.TabStyleColors(
                    foreground: baseLight.tabs.foreground,
                    activeBackground: MewtyColor(r8: 25, g8: 90, b8: 210),
                    activeForeground: .white,
                    activeBorder: nil,
                    hoverBackground: baseLight.tabs.hoverBackground,
                    cornerRadius: baseLight.tabs.cornerRadius,
                    indicator: baseLight.tabs.indicator,
                    indicatorColor: baseLight.tabs.indicatorColor,
                    indicatorSize: baseLight.tabs.indicatorSize,
                    activeWeight: baseLight.tabs.activeWeight
                ),
                container: baseLight.container
            )
            let activeRow = try #require(controller.railView.rowViewsForTesting[extraTabs.last!.id])
            let activeClose = try #require(activeRow.closeButtonView as? HoverTrackingView)
            activeRow.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: activeRow, localPoint: NSPoint(x: activeRow.bounds.midX, y: activeRow.bounds.midY)))
            activeClose.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: activeClose, localPoint: NSPoint(x: 9, y: 9)))

            activeRow.applyTheme(baseLight)
            let standardLightHover = activeClose.layer?.backgroundColor
            activeRow.applyTheme(invertedActiveLight)
            let invertedLightHover = activeClose.layer?.backgroundColor
            #expect(standardLightHover != nil)
            #expect(invertedLightHover != nil)
            #expect(standardLightHover != invertedLightHover)
            #expect(close5.isHidden == true)
        }
    }

    // MARK: - 9. Two-Line Agent Title Rows & Inbox Completed Agents

    @Test("Standard tab rail shows working directory on line 1 and agent title on line 2 without breaking hover ×, click targets, or inline rename")
    func twoLineStandardTabRowGeometryAndInlineRename() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let agyTab = store.createTab(profile: .agent(.agy, workingDirectory: "/Users/dev/mewty")) as! LayerTestSession
        agyTab.agentTitle = "优化左侧tab标题和修复inbox"
        agyTab.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        let shellTab = store.createTab(profile: .shell(workingDirectory: "/Users/dev/docs")) as! LayerTestSession

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let agyRow = try #require(controller.railView.rowViewsForTesting[agyTab.id])
        let shellRow = try #require(controller.railView.rowViewsForTesting[shellTab.id])

        // 1. Agent tab with title is 44pt (2 lines): line 1 = working directory format, line 2 = agent title!
        #expect(agyRow.bounds.height == 44)
        #expect(agyRow.titleTextField.stringValue == "mewty · agy")
        #expect(agyRow.subtitleTextField.isHidden == false)
        #expect(agyRow.subtitleTextField.stringValue == "优化左侧tab标题和修复inbox")
        #expect(shellRow.bounds.height == 28)
        #expect(shellRow.titleTextField.stringValue == "docs")
        #expect(shellRow.subtitleTextField.isHidden == true)

        // Stage header still displays the agent title when agyTab is active.
        store.selectTab(id: agyTab.id)
        #expect(controller.stageView.headerView.currentTitleText == "优化左侧tab标题和修复inbox")

        // 2. Hover × aligns with Line 1, never intersects Line 2 subtitle or subagent pill;
        //    clicking directly below × on Line 2 routes to TabRowView (selects tab, never closes!).
        store.selectTab(id: shellTab.id)
        window.contentView?.layoutSubtreeIfNeeded()
        agyRow.mouseEntered(with: try makeEnterExitEvent(type: .mouseEntered, in: agyRow, localPoint: NSPoint(x: agyRow.bounds.midX, y: agyRow.bounds.midY)))
        window.contentView?.layoutSubtreeIfNeeded()

        let closeBtn = agyRow.closeButtonView
        #expect(closeBtn.isHidden == false)
        #expect(!closeBtn.frame.intersects(agyRow.titleTextField.frame))
        #expect(!closeBtn.frame.intersects(agyRow.subtitleTextField.frame))
        #expect(!closeBtn.frame.intersects(agyRow.subagentDisclosureView.frame))
        #expect(!agyRow.titleTextField.frame.intersects(agyRow.subtitleTextField.frame))

        let belowCloseOnLine2 = NSPoint(x: closeBtn.frame.midX, y: agyRow.subtitleTextField.frame.midY)
        #expect(window.contentView?.hitTest(agyRow.convert(belowCloseOnLine2, to: window.contentView)) === agyRow)

        // 3. Inline rename prefills Line 1 (`mewty · agy`), hides Line 2 while editing,
        //    and restores Line 2 cleanly on cancel or distinct rename!
        agyRow.beginInlineRename()
        #expect(agyRow.renameTextField.stringValue == "mewty · agy")
        #expect(agyRow.subtitleTextField.isHidden == true)
        agyRow.finishInlineRename(commit: false)
        #expect(agyRow.subtitleTextField.isHidden == false)
        #expect(agyRow.subtitleTextField.stringValue == "优化左侧tab标题和修复inbox")

        agyRow.beginInlineRename()
        agyRow.renameTextField.stringValue = "Main Workspace"
        agyRow.finishInlineRename(commit: true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(agyRow.titleTextField.stringValue == "Main Workspace")
        #expect(agyRow.subtitleTextField.isHidden == false)
        #expect(agyRow.subtitleTextField.stringValue == "优化左侧tab标题和修复inbox")

        // 4. Clearing agentTitle collapses row smoothly back to 28pt (1 line)
        agyTab.agentTitle = nil
        agyTab.onChange?(agyTab)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(agyRow.bounds.height == 28)
        #expect(agyRow.subtitleTextField.isHidden == true)
    }

    @Test("Inbox mode displays completed agents in priority order, keeps them after clicking, excludes plain idle shells, and colors badges semantically")
    func inboxDisplaysCompletedAgentsAndSemanticBadges() throws {
        let (settings, tempDir) = try makeIsolatedSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { LayerTestSession(profile: $0) }
        let idleShell = store.createTab(profile: .shell(workingDirectory: "/tmp/shell-only")) as! LayerTestSession
        let runningCodex = store.createTab(profile: .agent(.codex, workingDirectory: "/tmp/codex-repo")) as! LayerTestSession
        runningCodex.status = .running
        runningCodex.agentTitle = "Build worker"

        let completedReadAgy = store.createTab(profile: .agent(.agy, workingDirectory: "/tmp/agy-done")) as! LayerTestSession
        completedReadAgy.status = .idle
        completedReadAgy.hasUnreadNotification = false
        completedReadAgy.agentTitle = "Finished refactor"

        let completedUnreadClaude = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/claude-done")) as! LayerTestSession
        completedUnreadClaude.status = .idle
        completedUnreadClaude.hasUnreadNotification = true
        completedUnreadClaude.agentTitle = "Tests passing"

        let waitingPi = store.createTab(profile: .agent(.pi, workingDirectory: "/tmp/pi-wait")) as! LayerTestSession
        waitingPi.status = .waitingInput
        waitingPi.latestNotification = "Approve shell tool?"

        // Select idleShell so unread state on background tabs stays intact.
        store.selectTab(id: idleShell.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let theme = ThemeManager.shared.activeTheme

        // 1. While waitingPi is waitingInput -> inbox badge is shown in red (`danger`).
        #expect(controller.railView.inboxButton.showsBadgeDot == true)
        #expect(controller.railView.inboxButton.badgeColor?.hexRGB == theme.danger.hexRGB)

        // 2. Inbox mode surfaces waiting -> unread completed -> read completed -> running, excluding plain idle shell!
        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()

        #expect(controller.railView.visibleTabIDsForTesting == [
            waitingPi.id,
            completedUnreadClaude.id,
            completedReadAgy.id,
            runningCodex.id,
        ])

        let agyInboxRow = try #require(controller.railView.rowViewsForTesting[completedReadAgy.id])
        #expect(agyInboxRow.titleTextField.stringValue == "agy-done · agy")
        #expect(agyInboxRow.subtitleTextField.stringValue == "Done · Finished refactor")

        let codexInboxRow = try #require(controller.railView.rowViewsForTesting[runningCodex.id])
        #expect(codexInboxRow.titleTextField.stringValue == "codex-repo · codex")
        #expect(codexInboxRow.subtitleTextField.stringValue == "Running · Build worker")

        // 3. Clicking unread completed Claude tab clears its unread flag, yet it REMAINS visible in Inbox!
        store.selectTab(id: completedUnreadClaude.id)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(completedUnreadClaude.hasUnreadNotification == false)
        #expect(controller.railView.visibleTabIDsForTesting.contains(completedUnreadClaude.id) == true)

        // 4. Resolve waitingPi to completed (unread) -> badge dot switches from red to green (`success`)!
        waitingPi.status = .idle
        waitingPi.latestNotification = nil
        waitingPi.hasUnreadNotification = true
        waitingPi.onChange?(waitingPi)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.railView.inboxButton.showsBadgeDot == true)
        #expect(controller.railView.inboxButton.badgeColor?.hexRGB == theme.success.hexRGB)

        // 5. Collapsed group containing ONLY an unread completed agent shows a green collapsed dot (not red!).
        controller.railView.setInboxMode(false)
        let group = try #require(store.createGroup(name: "Completed Layer", color: .green, tabIDs: [waitingPi.id]))
        store.setGroupCollapsed(id: group.id, collapsed: true)
        window.contentView?.layoutSubtreeIfNeeded()
        let groupHeader = try #require(controller.railView.groupHeaderViewsForTesting[group.id])
        #expect(groupHeader.collapsedStatusDotView.isHidden == false)
        #expect(groupHeader.collapsedStatusDotView.layer?.backgroundColor == theme.statusColor(for: .idle, agentKind: .claude).cgColor)

        // 6. When ONLY read completed agents exist (0 waiting, 0 running, 0 unread), Inbox STILL shows them!
        store.ungroup(id: group.id)
        waitingPi.hasUnreadNotification = false
        runningCodex.status = .idle
        runningCodex.onChange?(runningCodex)
        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.railView.inboxButton.showsBadgeDot == false)
        #expect(Set(controller.railView.visibleTabIDsForTesting) == Set([
            runningCodex.id,
            completedReadAgy.id,
            completedUnreadClaude.id,
            waitingPi.id,
        ]))

        // 7. Closing all agent tabs leaving only plain idleShell empties Inbox cleanly.
        store.closeTabs(ids: [runningCodex.id, completedReadAgy.id, completedUnreadClaude.id, waitingPi.id])
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.railView.visibleTabIDsForTesting.isEmpty == true)
    }
}

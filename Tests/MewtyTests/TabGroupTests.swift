import AppKit
import Darwin
import Foundation
import Testing
@testable import MewtyCore

@MainActor
private final class GroupTestSession: TabSessionProviding {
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
    var jumpedPromptIDs: [String] = []
    var jumpedSubagentIDs: [String] = []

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
        let dir = profile.workingDirectory ?? "/tmp/mewty"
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

    func markNotificationsRead() {
        hasUnreadNotification = false
    }

    func jumpToPrompt(id: String) -> Bool {
        jumpedPromptIDs.append(id)
        return true
    }

    func jumpToSubagent(id: String) -> Bool {
        jumpedSubagentIDs.append(id)
        return true
    }

    func currentProcessTree() -> [ProcessDescriptor] { [] }

    func terminate() {
        terminateCallCount += 1
        hasExited = true
    }

    func simulateSpontaneousExit() {
        hasExited = true
        onExited?(self)
    }
}

@MainActor
private func makeGroupTestMouseEvent(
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
private func makeGroupTestEnterExitEvent(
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
private func triggerGroupTestMenuItem(_ item: NSMenuItem) {
    guard let action = item.action, let target = item.target as? NSObject else {
        Issue.record("Menu item '\(item.title)' missing target/action")
        return
    }
    _ = target.perform(action, with: item)
}

@MainActor
private func makeIsolatedGroupSettings() throws -> (settings: MewtySettings, tempDir: URL) {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mewty-tab-groups-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
    return (settings, tempDir)
}

@MainActor
private func assertGroupInvariants(_ store: TabStore) {
    let snapshots = store.snapshots
    #expect(snapshots.count == store.sessions.count)

    // Invariant 2: No empty groups ever exist.
    for group in store.groups {
        let memberIDs = store.tabIDs(inGroup: group.id)
        #expect(!memberIDs.isEmpty)
    }

    // Invariant 1 & 3: Each group's tabs are strictly contiguous in `sessions`,
    // each tab belongs to at most one valid group, and `groups` matches appearance order.
    var seenFinishedGroups = Set<UUID>()
    var currentGroupID: UUID?
    var observedGroupOrder: [UUID] = []
    var assignedTabIDs = Set<UUID>()

    for (session, snapshot) in zip(store.sessions, snapshots) {
        let storeGroup = store.group(forTabID: session.id)
        #expect(storeGroup == snapshot.group)
        if let group = storeGroup {
            #expect(store.groups.contains(group))
            #expect(assignedTabIDs.insert(session.id).inserted)
            if currentGroupID != group.id {
                if let prev = currentGroupID {
                    seenFinishedGroups.insert(prev)
                }
                #expect(!seenFinishedGroups.contains(group.id))
                observedGroupOrder.append(group.id)
                currentGroupID = group.id
            }
        } else {
            if let prev = currentGroupID {
                seenFinishedGroups.insert(prev)
                currentGroupID = nil
            }
        }
    }

    #expect(observedGroupOrder == store.groups.map(\.id))
}

@Suite("Colored Subheading Tab Groups")
@MainActor
struct TabGroupTests {
    @Test("Enforces all three invariants across create, move, remove, close, spontaneous exit, and ungroup")
    func invariantsAcrossMutations() throws {
        let store = TabStore { GroupTestSession(profile: $0) }
        let t1 = store.createTab(profile: .shell(workingDirectory: "/work/alpha")) as! GroupTestSession
        let t2 = store.createTab(profile: .shell(workingDirectory: "/work/beta")) as! GroupTestSession
        let t3 = store.createTab(profile: .shell(workingDirectory: "/work/gamma")) as! GroupTestSession
        let t4 = store.createTab(profile: .shell(workingDirectory: "/work/delta")) as! GroupTestSession
        let t5 = store.createTab(profile: .shell(workingDirectory: "/work/epsilon")) as! GroupTestSession
        assertGroupInvariants(store)

        // Create group A on t1, then move t3 and t5 into group A -> contiguous [t1, t3, t5, t2, t4].
        let groupA = try #require(store.createGroup(forTabID: t1.id))
        assertGroupInvariants(store)

        store.moveTabToGroup(tabID: t3.id, groupID: groupA.id)
        assertGroupInvariants(store)
        store.moveTabToGroup(tabID: t5.id, groupID: groupA.id)
        assertGroupInvariants(store)
        #expect(store.sessions.map(\.id) == [t1.id, t3.id, t5.id, t2.id, t4.id])
        #expect(store.tabIDs(inGroup: groupA.id) == [t1.id, t3.id, t5.id])

        // Removing FIRST member (t1) places it AFTER group A as ungrouped, preserving [t3, t5] order.
        store.removeTabFromGroup(tabID: t1.id)
        assertGroupInvariants(store)
        #expect(store.group(forTabID: t1.id) == nil)
        #expect(store.sessions.map(\.id) == [t3.id, t5.id, t1.id, t2.id, t4.id])

        // Put t1 back into group A (appends after last member t5 -> [t3, t5, t1, t2, t4]),
        // then remove MIDDLE member (t5) -> placed after group A ([t3, t1, t5, t2, t4]).
        store.moveTabToGroup(tabID: t1.id, groupID: groupA.id)
        assertGroupInvariants(store)
        #expect(store.tabIDs(inGroup: groupA.id) == [t3.id, t5.id, t1.id])

        store.removeTabFromGroup(tabID: t5.id)
        assertGroupInvariants(store)
        #expect(store.sessions.map(\.id) == [t3.id, t1.id, t5.id, t2.id, t4.id])

        // Creating a NEW group from a tab already in group A (t3) removes it from group A first.
        let groupB = try #require(store.createGroup(forTabID: t3.id))
        assertGroupInvariants(store)
        #expect(store.tabIDs(inGroup: groupA.id) == [t1.id])
        #expect(store.tabIDs(inGroup: groupB.id) == [t3.id])
        #expect(store.sessions.map(\.id) == [t1.id, t3.id, t5.id, t2.id, t4.id])

        // Moving inactive tab into a collapsed group keeps target group collapsed;
        // moving ACTIVE tab into a collapsed group expands target group!
        store.selectTab(id: t4.id)
        store.setGroupCollapsed(id: groupB.id, collapsed: true)
        #expect(store.groups.first(where: { $0.id == groupB.id })?.isCollapsed == true)

        store.moveTabToGroup(tabID: t2.id, groupID: groupB.id)
        assertGroupInvariants(store)
        #expect(store.groups.first(where: { $0.id == groupB.id })?.isCollapsed == true)
        #expect(store.tabIDs(inGroup: groupB.id) == [t3.id, t2.id])

        store.moveTabToGroup(tabID: t4.id, groupID: groupB.id)
        assertGroupInvariants(store)
        #expect(store.groups.first(where: { $0.id == groupB.id })?.isCollapsed == false)
        #expect(store.tabIDs(inGroup: groupB.id) == [t3.id, t2.id, t4.id])

        // Moving sole member t1 of group A into group B automatically prunes empty group A!
        store.moveTabToGroup(tabID: t1.id, groupID: groupB.id)
        assertGroupInvariants(store)
        #expect(store.groups.map(\.id) == [groupB.id])

        // Closing and spontaneous exit keep remaining members contiguous; closing all members prunes group.
        let groupC = try #require(store.createGroup(forTabID: t5.id))
        assertGroupInvariants(store)
        t5.simulateSpontaneousExit()
        assertGroupInvariants(store)
        #expect(!store.groups.contains(where: { $0.id == groupC.id }))

        // Ungroup dissolves group without closing or reordering any tabs!
        let orderBeforeUngroup = store.sessions.map(\.id)
        store.ungroup(id: groupB.id)
        assertGroupInvariants(store)
        #expect(store.groups.isEmpty)
        #expect(store.sessions.map(\.id) == orderBeforeUngroup)
    }

    @Test("Assigns default projectName with case-insensitive duplicate numbering and cycles cool colors skipping gray")
    func defaultNamingAndAutoColorCycling() throws {
        let store = TabStore { GroupTestSession(profile: $0) }
        let m1 = store.createTab(profile: .shell(workingDirectory: "/code/mewty"))
        let m2 = store.createTab(profile: .shell(workingDirectory: "/other/MEWTY"))
        let m3 = store.createTab(profile: .shell(workingDirectory: "/third/Mewty"))
        let t4 = store.createTab(profile: .shell(workingDirectory: "/code/api"))
        let t5 = store.createTab(profile: .shell(workingDirectory: "/code/web"))
        let t6 = store.createTab(profile: .shell(workingDirectory: "/code/docs"))

        let activeBefore = store.activeTabID
        let g1 = try #require(store.createGroup(forTabID: m1.id))
        #expect(g1.name == "mewty")
        #expect(g1.color == .blue)
        // Creating a group on a background tab does not change active selection.
        #expect(store.activeTabID == activeBefore)

        let g2 = try #require(store.createGroup(forTabID: m2.id))
        #expect(g2.name == "MEWTY 2")
        #expect(g2.color == .violet)

        let g3 = try #require(store.createGroup(forTabID: m3.id))
        #expect(g3.name == "Mewty 3")
        #expect(g3.color == .teal)

        let g4 = try #require(store.createGroup(forTabID: t4.id))
        #expect(g4.name == "api")
        #expect(g4.color == .pink)

        // All 4 cool colors are now used -> cycles back to blue -> violet; gray is never auto-assigned.
        let g5 = try #require(store.createGroup(forTabID: t5.id))
        #expect(g5.color == .blue)

        // Even if a group is manually set to gray, gray never enters auto-assignment and freed color is reused first.
        store.setGroupColor(id: g3.id, color: .gray)
        let g6 = try #require(store.createGroup(forTabID: t6.id))
        #expect(g6.color == .teal)
        #expect(store.groups.allSatisfy { $0.id == g3.id || $0.color != .gray })

        // Creating a new group from a tab that is the SOLE member of an existing group removes the old empty group first,
        // freeing `.teal` so it is immediately reassigned; a 7th group then continues the cycle at `.violet`.
        let g6Recreated = try #require(store.createGroup(forTabID: t6.id))
        #expect(g6Recreated.name == "docs")
        #expect(g6Recreated.color == .teal)

        let t7 = store.createTab(profile: .shell(workingDirectory: "/code/ops"))
        let g7 = try #require(store.createGroup(forTabID: t7.id))
        #expect(g7.color == .violet)
        assertGroupInvariants(store)
    }

    @Test("Auto-joins active tab's group only when creating single tabs with nil workingDirectory")
    func autoJoinAndNonJoiningCases() throws {
        let store = TabStore { GroupTestSession(profile: $0) }
        let gTab1 = store.createTab(profile: .shell(workingDirectory: "/work/app"))
        let gTab2 = store.createTab(profile: .agent(.claude, workingDirectory: "/work/app"))
        let ungroupedTail = store.createTab(profile: .shell(workingDirectory: "/work/other"))

        let group = try #require(store.createGroup(forTabID: gTab1.id))
        store.moveTabToGroup(tabID: gTab2.id, groupID: group.id)
        #expect(store.sessions.map(\.id) == [gTab1.id, gTab2.id, ungroupedTail.id])

        // 1. Active tab is gTab1 (first member of group): new tab with workingDirectory == nil (⌘T / ⌘⇧T / +)
        //    joins the group and lands AFTER the last member (gTab2), before ungroupedTail!
        store.selectTab(id: gTab1.id)
        let joinedShell = store.createTab(profile: .shell())
        let joinedAgent = store.createTab(profile: .agent(.codex))
        #expect(store.group(forTabID: joinedShell.id)?.id == group.id)
        #expect(store.group(forTabID: joinedAgent.id)?.id == group.id)
        #expect(store.sessions.map(\.id) == [gTab1.id, gTab2.id, joinedShell.id, joinedAgent.id, ungroupedTail.id])
        assertGroupInvariants(store)

        // 2. Explicit workingDirectory (e.g. `mew path` or Details "New Tab in Directory") does NOT join group -> appended to end.
        let explicitDirTab = store.createTab(profile: .shell(workingDirectory: "/work/cli-opened"))
        #expect(store.group(forTabID: explicitDirTab.id) == nil)
        #expect(store.sessions.last?.id == explicitDirTab.id)

        // 3. Batch launchProfiles / launchRecipe NEVER joins active tab's group -> appended to end.
        store.selectTab(id: gTab1.id)
        store.launchProfiles([.shell(), .agent(.claude, workingDirectory: "/work/batch")])
        let recipe = MewtyRecipe(
            name: "Pair",
            tabs: [RecipeTabItem(workingDirectory: "/work/recipe", agentKind: .shell)]
        )
        store.launchRecipe(recipe)

        let suffixIDs = Array(store.sessions.suffix(3).map(\.id))
        for id in suffixIDs {
            #expect(store.group(forTabID: id) == nil)
        }

        // 4. When active tab is ungrouped, createTab(profile: .shell()) stays ungrouped at the end.
        store.selectTab(id: ungroupedTail.id)
        let ungroupedNew = store.createTab(profile: .shell())
        #expect(store.group(forTabID: ungroupedNew.id) == nil)
        #expect(store.sessions.last?.id == ungroupedNew.id)
        assertGroupInvariants(store)
    }

    @Test("Every tab selection path automatically expands a collapsed group")
    func everySelectionPathExpandsCollapsedGroup() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let t1 = store.createTab(profile: .agent(.claude, workingDirectory: "/work/one")) as! GroupTestSession
        t1.promptHistory = [PromptHistoryEntry(id: "p1", text: "Fix bug", agentKind: .claude)]
        t1.subagents = [SubagentNode(id: "sub-1", name: "Explore", state: .done)]
        let t2 = store.createTab(profile: .shell(workingDirectory: "/work/one")) as! GroupTestSession
        let t3 = store.createTab(profile: .shell(workingDirectory: "/work/outside")) as! GroupTestSession

        let group = try #require(store.createGroup(forTabID: t1.id))
        store.moveTabToGroup(tabID: t2.id, groupID: group.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }

        func collapseAndFocusOutside() {
            store.selectTab(id: t3.id)
            store.setGroupCollapsed(id: group.id, collapsed: true)
            #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == true)
        }

        // 1. ⌘1–9 shortcut
        collapseAndFocusOutside()
        controller.selectTabShortcut(slot: 1)
        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        // 2. ⌃⇥ / ⌘⇧] (next tab) and ⌃⇧⇥ / ⌘⇧[ (previous tab)
        collapseAndFocusOutside()
        controller.selectNextTab(nil) // wraps from t3 -> t1
        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        collapseAndFocusOutside()
        controller.selectPreviousTab(nil) // steps back from t3 -> t2
        #expect(store.activeTabID == t2.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        // 3. ⌘⇧U (next waiting tab)
        collapseAndFocusOutside()
        t1.status = .waitingInput
        controller.selectNextWaitingTab(nil)
        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)
        t1.status = .idle

        // 4. Command Palette (.selectTab and .selectSubagent)
        collapseAndFocusOutside()
        controller.executeQuickSwitcherAction(.selectTab(t2.id))
        #expect(store.activeTabID == t2.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        collapseAndFocusOutside()
        controller.executeQuickSwitcherAction(.selectSubagent(tabID: t1.id, subagentID: "sub-1"))
        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        // 5. Clicking notification (tab and subagent targets)
        collapseAndFocusOutside()
        controller.navigateToNotificationTarget(tabID: t1.id)
        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        collapseAndFocusOutside()
        t1.isSubagentTreeExpanded = false
        controller.navigateToNotificationTarget(tabID: t1.id, subagentID: "sub-1")
        #expect(store.activeTabID == t1.id)
        #expect(t1.isSubagentTreeExpanded == true)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        // 6. Jump to prompt (both from another tab AND when already active inside a manually collapsed group!)
        collapseAndFocusOutside()
        #expect(store.jumpToPrompt(tabID: t1.id, promptID: "p1") == true)
        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        store.setGroupCollapsed(id: group.id, collapsed: true)
        #expect(store.activeTabID == t1.id)
        #expect(store.jumpToPrompt(tabID: t1.id, promptID: "p1") == true)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        // 7. Jump to subagent directly
        collapseAndFocusOutside()
        #expect(store.jumpToSubagent(tabID: t1.id, subagentID: "sub-1") == true)
        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)

        // Jumping to a prompt within the already active tab keeps its selected subagent.
        #expect(store.jumpToPrompt(tabID: t1.id, promptID: "p1") == true)
        #expect(store.selectedSubagentID == "sub-1")

        // 8. Closing active tab (t3) activates adjacent neighbor (t2) inside collapsed group and expands it!
        collapseAndFocusOutside()
        store.closeActiveTab()
        #expect(store.activeTabID == t2.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)
    }

    @Test("Collapsing preserves ⌘1–9 numbering, left-click toggles without changing selection, middle-click is no-op, and active-in-collapsed highlights pill")
    func collapseNumberingClicksGeometryAndAccessibility() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let t1 = store.createTab(profile: .shell(workingDirectory: "/work/mewty")) as! GroupTestSession
        let t2 = store.createTab(profile: .shell(workingDirectory: "/work/mewty")) as! GroupTestSession
        let t3 = store.createTab(profile: .shell(workingDirectory: "/work/docs")) as! GroupTestSession

        let group = try #require(store.createGroup(forTabID: t1.id))
        store.moveTabToGroup(tabID: t2.id, groupID: group.id)
        store.selectTab(id: t1.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        controller.applyTheme(ThemeManager.fallbackPaper, syncGhostty: false)
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])
        let row1 = try #require(controller.railView.rowViewsForTesting[t1.id])
        let row3 = try #require(controller.railView.rowViewsForTesting[t3.id])

        // Geometry & expanded state: height 22, title alignment minX=10 aligned with tab status dot x=10, no count/dot/bg.
        let titleAlign = header.titleTextField.alignmentRect(forFrame: header.titleTextField.frame)
        #expect(header.bounds.height == 22)
        #expect(header.titleTextField.font == UITypography.badge)
        #expect(abs(titleAlign.minX - row1.statusDotView.frame.minX) <= 0.5)
        #expect(titleAlign.minX == 10)
        #expect(header.countTextField.isHidden == true)
        #expect(header.collapsedStatusDotView.isHidden == true)
        #expect(header.pillBackgroundViewForTesting.layer?.backgroundColor == NSColor.clear.cgColor)
        #expect(header.accessibilityRole() == .button)
        let expandedLabel = try #require(header.accessibilityLabel())
        #expect(expandedLabel.contains("mewty"))
        #expect(expandedLabel.contains("2 tabs"))
        #expect(expandedLabel.contains("expanded"))

        // Hover uses tabHoverBackground & matching corner radius.
        let center = NSPoint(x: header.bounds.midX, y: header.bounds.midY)
        header.mouseEntered(with: try makeGroupTestEnterExitEvent(type: .mouseEntered, in: header, localPoint: center))
        #expect(header.pillBackgroundViewForTesting.layer?.backgroundColor == ThemeManager.fallbackPaper.tabHoverBackground.cgColor)
        #expect(header.pillBackgroundViewForTesting.layer?.cornerRadius == ThemeManager.fallbackPaper.tabCornerRadius)
        header.mouseExited(with: try makeGroupTestEnterExitEvent(type: .mouseExited, in: header, localPoint: NSPoint(x: -10, y: -10)))

        // Middle-click on group header does nothing.
        header.otherMouseDown(with: try makeGroupTestMouseEvent(type: .otherMouseDown, in: header, localPoint: center, buttonNumber: 2))
        header.otherMouseUp(with: try makeGroupTestMouseEvent(type: .otherMouseUp, in: header, localPoint: center, buttonNumber: 2))
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == false)
        #expect(store.sessions.count == 3)

        // Left-click collapses group WITHOUT changing activeTabID (t1 remains active inside collapsed group!).
        header.mouseDown(with: try makeGroupTestMouseEvent(type: .leftMouseDown, in: header, localPoint: center, buttonNumber: 0))
        header.mouseUp(with: try makeGroupTestMouseEvent(type: .leftMouseUp, in: header, localPoint: center, buttonNumber: 0))
        window.contentView?.layoutSubtreeIfNeeded()

        #expect(store.activeTabID == t1.id)
        #expect(store.groups.first(where: { $0.id == group.id })?.isCollapsed == true)
        #expect(controller.railView.visibleTabIDsForTesting == [t3.id])

        // Active tab inside collapsed group highlights header with tabActiveBackground & tabActiveBorder!
        #expect(header.pillBackgroundViewForTesting.layer?.backgroundColor == ThemeManager.fallbackPaper.tabActiveBackground.cgColor)
        #expect(header.pillBackgroundViewForTesting.layer?.borderWidth == 1)
        #expect(header.pillBackgroundViewForTesting.layer?.borderColor == ThemeManager.fallbackPaper.tabActiveBorder?.cgColor)

        // Collapsed count sits 5pt after group name; t3 keeps shortcut badge "3" (NOT "1"!).
        #expect(header.countTextField.isHidden == false)
        #expect(header.countTextField.stringValue == "2")
        let collapsedTitleAlign = header.titleTextField.alignmentRect(forFrame: header.titleTextField.frame)
        let collapsedCountAlign = header.countTextField.alignmentRect(forFrame: header.countTextField.frame)
        #expect(abs(collapsedCountAlign.minX - collapsedTitleAlign.maxX - 5) <= 0.5)
        #expect(row3.indexTextField.stringValue == "3")
        let collapsedLabel = try #require(header.accessibilityLabel())
        #expect(collapsedLabel.contains("collapsed"))

        // ⌘3 still selects t3 directly.
        controller.selectTabShortcut(slot: 3)
        #expect(store.activeTabID == t3.id)
    }

    @Test("Collapsed status dot follows waiting > running (breathing) > unread completed > none priority and aligns with tab index column")
    func collapsedStatusDotPriorityAndAlignment() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let a = store.createTab(profile: .agent(.claude, workingDirectory: "/work/mewty")) as! GroupTestSession
        let b = store.createTab(profile: .agent(.codex, workingDirectory: "/work/mewty")) as! GroupTestSession
        let c = store.createTab(profile: .shell(workingDirectory: "/work/other")) as! GroupTestSession
        a.status = .idle
        b.status = .idle
        store.selectTab(id: c.id)

        let group = try #require(store.createGroup(forTabID: a.id))
        store.moveTabToGroup(tabID: b.id, groupID: group.id)
        store.setGroupCollapsed(id: group.id, collapsed: true)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let theme = ThemeManager.fallbackNord
        controller.applyTheme(theme, syncGhostty: false)
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])
        let rowC = try #require(controller.railView.rowViewsForTesting[c.id])
        let dot = header.collapsedStatusDotView

        // 1. All idle & read -> dot is hidden.
        #expect(dot.isHidden == true)

        // 2. Unread completed -> green dot, not breathing, centered 13pt from right edge (aligned with row index column).
        a.hasUnreadNotification = true
        a.onChange?(a)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(dot.isHidden == false)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.backgroundColor == theme.statusColor(for: .idle).cgColor)
        #expect(dot.bounds.width == 6)
        #expect(abs(dot.frame.midX - (header.bounds.maxX - 13)) <= 0.5)
        #expect(abs(dot.frame.midX - rowC.indexTextField.frame.midX) <= 0.5)

        // 3. Running (or active subagent) beats unread completed -> yellow breathing dot.
        b.subagents = [SubagentNode(id: "s1", name: "Worker", state: .running)]
        b.onChange?(b)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(dot.isHidden == false)
        #expect(dot.isBreathing == true)
        #expect(dot.layer?.backgroundColor == theme.statusColor(for: .running).cgColor)

        // 4. Waiting / intervention (or subagent needing attention) beats running -> red non-breathing dot.
        a.subagents = [SubagentNode(id: "s2", name: "Blocked", state: .waitingInput)]
        a.onChange?(a)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(dot.isHidden == false)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.backgroundColor == theme.statusColor(for: .waitingInput).cgColor)
    }

    @Test("Inbox mode hides group headers and flattens tabs including members of collapsed groups")
    func inboxModeHidesGroups() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let groupedWaiting = store.createTab(profile: .agent(.claude, workingDirectory: "/work/mewty")) as! GroupTestSession
        groupedWaiting.status = .waitingInput
        let ungroupedRunning = store.createTab(profile: .agent(.codex, workingDirectory: "/work/api")) as! GroupTestSession
        ungroupedRunning.status = .running

        let group = try #require(store.createGroup(forTabID: groupedWaiting.id))
        store.setGroupCollapsed(id: group.id, collapsed: true)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        #expect(controller.railView.visibleGroupIDsForTesting == [group.id])
        #expect(controller.railView.visibleTabIDsForTesting == [ungroupedRunning.id])

        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()

        #expect(controller.railView.visibleGroupIDsForTesting.isEmpty)
        #expect(controller.railView.visibleTabIDsForTesting == [groupedWaiting.id, ungroupedRunning.id])
        let inboxRow = try #require(controller.railView.rowViewsForTesting[groupedWaiting.id])
        #expect(inboxRow.titleTextField.stringValue == "mewty · claude")
    }

    @Test("Deduplicates matching projectName on Line 1 while preserving custom titles, distinct group names, Inbox, tooltips, palette, window title, and rename prefill")
    func projectNameDeduplicationAndExceptions() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let agentTab = store.createTab(profile: .agent(.claude, workingDirectory: "/work/mewty")) as! GroupTestSession
        agentTab.agentTitle = "Implement colored subheadings"
        let shellTab = store.createTab(profile: .shell(workingDirectory: "/work/mewty")) as! GroupTestSession
        let customShellTab = store.createTab(profile: .shell(workingDirectory: "/work/mewty")) as! GroupTestSession
        customShellTab.baseTitle = "vim Package.swift"

        let group = try #require(store.createGroup(forTabID: agentTab.id))
        store.moveTabToGroup(tabID: shellTab.id, groupID: group.id)
        store.moveTabToGroup(tabID: customShellTab.id, groupID: group.id)
        // Case-insensitive match ("MEWTY" vs "mewty") still deduplicates!
        store.renameGroup(id: group.id, name: "MEWTY")
        store.selectTab(id: shellTab.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let agentRow = try #require(controller.railView.rowViewsForTesting[agentTab.id])
        let shellRow = try #require(controller.railView.rowViewsForTesting[shellTab.id])
        let programShellRow = try #require(controller.railView.rowViewsForTesting[customShellTab.id])

        // 1. Deduplicated rail titles: `claude` for agent, `shell` for plain shell, untouched for `vim Package.swift`.
        #expect(agentRow.titleTextField.stringValue == "claude")
        #expect(agentRow.subtitleTextField.isHidden == false)
        #expect(agentRow.subtitleTextField.stringValue == "Implement colored subheadings")
        #expect(shellRow.titleTextField.stringValue == "shell")
        #expect(programShellRow.titleTextField.stringValue == "vim Package.swift")

        // Redundant agentTitle equal to deduplicated Line 1 ("claude") or projectName ("mewty") collapses Line 2.
        agentTab.agentTitle = "claude"
        agentTab.onChange?(agentTab)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(agentRow.subtitleTextField.isHidden == true)

        agentTab.agentTitle = "Implement colored subheadings"
        agentTab.onChange?(agentTab)
        window.contentView?.layoutSubtreeIfNeeded()

        // 2. Window title, tooltip, and Command Palette still show full names!
        #expect(window.title == "mewty")
        #expect(agentRow.toolTip?.contains("mewty · claude") == true)
        let catalog = QuickSwitcherSearchEngine.buildCatalog(snapshots: store.snapshots)
        let shellPaletteItem = try #require(catalog.first { $0.id == "tab:\(shellTab.id.uuidString)" })
        #expect(shellPaletteItem.title == "mewty")

        // 3. Inline rename pre-fills the FULL original title (`mewty · claude` / `mewty`), not `claude` / `shell`!
        agentRow.beginInlineRename()
        #expect(agentRow.renameTextField.stringValue == "mewty · claude")
        agentRow.finishInlineRename(commit: false)

        shellRow.beginInlineRename()
        #expect(shellRow.renameTextField.stringValue == "mewty")
        shellRow.finishInlineRename(commit: false)

        // 4. Exception: Custom title overrides deduplication.
        store.renameTab(id: agentTab.id, title: "Core Refactor")
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(agentRow.titleTextField.stringValue == "Core Refactor")
        store.renameTab(id: agentTab.id, title: nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(agentRow.titleTextField.stringValue == "claude")

        // 5. Exception: Group name different from projectName restores full titles immediately.
        store.renameGroup(id: group.id, name: "Frontend")
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(agentRow.titleTextField.stringValue == "mewty · claude")
        #expect(shellRow.titleTextField.stringValue == "mewty")

        // 6. Exception: Inbox mode always shows full title even when group name matches projectName.
        store.renameGroup(id: group.id, name: "mewty")
        controller.railView.setInboxMode(true)
        window.contentView?.layoutSubtreeIfNeeded()
        let inboxAgentRow = try #require(controller.railView.rowViewsForTesting[agentTab.id])
        #expect(inboxAgentRow.titleTextField.stringValue == "mewty · claude")
    }

    @Test("Group header inline rename supports Return commit, Escape cancel, focus-loss commit, CJK IME composition, and blank fallback")
    func groupHeaderInlineRenameLifecycle() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let tab = store.createTab(profile: .shell(workingDirectory: "/work/mewty"))
        let group = try #require(store.createGroup(forTabID: tab.id))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        var observedActions: [TabRailAction] = []
        let baseHandler = controller.railView.onAction
        controller.railView.onAction = { action in
            observedActions.append(action)
            baseHandler?(action)
        }

        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])

        // 1. IME marked text: Return & Escape must not commit/cancel while composing CJK characters.
        header.beginInlineRename()
        #expect(header.isEditingTitleForTesting == true)
        #expect(header.renameTextField.stringValue == "mewty")
        let editor = try #require(header.renameTextField.currentEditor() as? NSTextView)
        editor.setMarkedText(
            "fenzu",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: 0, length: editor.string.utf16.count)
        )
        #expect(editor.hasMarkedText() == true)
        #expect(header.control(header.renameTextField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(header.control(header.renameTextField, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == false)
        #expect(header.isEditingTitleForTesting == true)
        editor.unmarkText()

        // 2. Escape cancels and restores terminal focus without changing group name.
        header.renameTextField.stringValue = "Discarded"
        #expect(header.control(header.renameTextField, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true)
        #expect(header.isEditingTitleForTesting == false)
        #expect(store.groups.first?.name == "mewty")
        #expect(observedActions.last == .finishInlineRename)

        // 3. Return commits new name and restores terminal focus.
        header.beginInlineRename()
        let editor2 = try #require(header.renameTextField.currentEditor() as? NSTextView)
        header.renameTextField.stringValue = "Core Services"
        #expect(header.control(header.renameTextField, textView: editor2, doCommandBy: #selector(NSResponder.insertNewline(_:))) == true)
        #expect(header.isEditingTitleForTesting == false)
        #expect(store.groups.first?.name == "Core Services")
        #expect(observedActions.contains(.renameGroup(id: group.id, name: "Core Services")))
        #expect(observedActions.last == .finishInlineRename)

        // 4. Blank / whitespace input keeps previous name untouched.
        header.beginInlineRename()
        let editor3 = try #require(header.renameTextField.currentEditor() as? NSTextView)
        header.renameTextField.stringValue = "   \t  "
        #expect(header.control(header.renameTextField, textView: editor3, doCommandBy: #selector(NSResponder.insertNewline(_:))) == true)
        #expect(store.groups.first?.name == "Core Services")

        // 5. Losing focus commits pending non-empty edit.
        header.beginInlineRename()
        header.renameTextField.stringValue = "Blur Committed"
        window.makeFirstResponder(nil)
        #expect(header.isEditingTitleForTesting == false)
        #expect(store.groups.first?.name == "Blur Committed")
    }

    @Test("Tab row Group submenu and Group header 3-item context menu expose exact items and execute actions")
    func contextMenuItemsAndActions() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let t1 = store.createTab(profile: .shell(workingDirectory: "/work/alpha"))
        let t2 = store.createTab(profile: .shell(workingDirectory: "/work/beta"))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let row1 = try #require(controller.railView.rowViewsForTesting[t1.id])
        let row2 = try #require(controller.railView.rowViewsForTesting[t2.id])

        // 1. Before any groups exist: Group sits right before Copy Working Folder Path,
        //    and its submenu contains ONLY "New Group" (no separator, no Remove from Group).
        let initialMenu = row1.makeContextMenu()
        let nonSepTitles = initialMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        let groupIdx = try #require(nonSepTitles.firstIndex(of: "Group"))
        let copyIdx = try #require(nonSepTitles.firstIndex(of: "Copy Working Folder Path"))
        #expect(groupIdx + 1 == copyIdx)

        let initialSubmenu = try #require(initialMenu.item(withTitle: "Group")?.submenu)
        #expect(initialSubmenu.items.map(\.title) == ["New Group"])

        // Click "New Group" on row1 -> creates group "alpha".
        triggerGroupTestMenuItem(initialSubmenu.items[0])
        window.contentView?.layoutSubtreeIfNeeded()
        let groupAlpha = try #require(store.groups.first)
        #expect(groupAlpha.name == "alpha")

        // 2. Grouped tab's Group submenu: [alpha (checked, dot icon), separator, New Group, Remove from Group].
        let groupedMenu1 = row1.makeContextMenu()
        let groupedSub1 = try #require(groupedMenu1.item(withTitle: "Group")?.submenu)
        #expect(groupedSub1.items.count == 4)
        #expect(groupedSub1.items[0].title == "alpha")
        #expect(groupedSub1.items[0].state == .on)
        #expect(groupedSub1.items[0].image != nil)
        #expect(groupedSub1.items[1].isSeparatorItem == true)
        #expect(groupedSub1.items[2].title == "New Group")
        #expect(groupedSub1.items[3].title == "Remove from Group")

        // Ungrouped tab's Group submenu: [alpha (unchecked, dot icon), separator, New Group] (NO Remove from Group!).
        let ungroupedMenu2 = row2.makeContextMenu()
        let ungroupedSub2 = try #require(ungroupedMenu2.item(withTitle: "Group")?.submenu)
        #expect(ungroupedSub2.items.count == 3)
        #expect(ungroupedSub2.items[0].title == "alpha")
        #expect(ungroupedSub2.items[0].state == .off)
        #expect(ungroupedSub2.items[0].image != nil)
        #expect(ungroupedSub2.items[1].isSeparatorItem == true)
        #expect(ungroupedSub2.items[2].title == "New Group")

        // Click "alpha" on row2's Group submenu -> t2 joins groupAlpha!
        triggerGroupTestMenuItem(ungroupedSub2.items[0])
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(store.tabIDs(inGroup: groupAlpha.id) == [t1.id, t2.id])

        // Click "Remove from Group" on row2 -> removes t2 from groupAlpha!
        let row2GroupedSub = try #require(row2.makeContextMenu().item(withTitle: "Group")?.submenu)
        triggerGroupTestMenuItem(try #require(row2GroupedSub.item(withTitle: "Remove from Group")))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(store.group(forTabID: t2.id) == nil)

        // 3. Group header context menu has ONLY 3 items: Rename…, custom 5-swatch view (no submenu), Ungroup.
        let header = try #require(controller.railView.groupHeaderViewsForTesting[groupAlpha.id])
        let headerMenu = header.makeContextMenu()
        #expect(headerMenu.items.count == 3)
        #expect(headerMenu.items[0].title == "Rename…")
        #expect(headerMenu.items[1].submenu == nil)
        #expect(headerMenu.items[2].title == "Ungroup")

        let colorRow = try #require(headerMenu.items[1].view as? TabGroupColorMenuView)
        #expect(colorRow.swatchButtons.count == 5)
        #expect(colorRow.swatchButtons.map(\.groupColor) == [.blue, .violet, .teal, .pink, .gray])
        for swatch in colorRow.swatchButtons {
            let label = swatch.accessibilityLabel() ?? ""
            #expect(!label.isEmpty)
            #expect(swatch.isSelectedColor == (swatch.groupColor == .blue))
        }

        // Clicking gray swatch updates group color immediately.
        let graySwatch = try #require(colorRow.button(for: .gray))
        graySwatch.performClick(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(store.groups.first?.color == .gray)

        // Clicking Rename… starts inline rename; clicking Ungroup dissolves group.
        triggerGroupTestMenuItem(headerMenu.items[0])
        #expect(header.isEditingTitleForTesting == true)
        header.finishInlineRename(commit: false)

        triggerGroupTestMenuItem(headerMenu.items[2])
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(store.groups.isEmpty)
    }

    @Test("Stack spacing uses 0 after group header, 14 across group boundaries, and preserves intra-group tab/subagent spacing")
    func railSpacingValues() throws {
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let uTop = store.createTab(profile: .shell(workingDirectory: "/work/top")) as! GroupTestSession
        let g1a = store.createTab(profile: .agent(.claude, workingDirectory: "/work/g1")) as! GroupTestSession
        let g1b = store.createTab(profile: .agent(.codex, workingDirectory: "/work/g1")) as! GroupTestSession
        g1b.subagents = [
            SubagentNode(id: "s1", name: "Explore", state: .running),
            SubagentNode(id: "s2", name: "Verify", state: .running),
        ]
        let g2a = store.createTab(profile: .shell(workingDirectory: "/work/g2")) as! GroupTestSession
        let uBottom = store.createTab(profile: .shell(workingDirectory: "/work/bottom")) as! GroupTestSession

        let group1 = try #require(store.createGroup(forTabID: g1a.id))
        store.moveTabToGroup(tabID: g1b.id, groupID: group1.id)
        let group2 = try #require(store.createGroup(forTabID: g2a.id))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let rail = controller.railView
        let stack = rail.stackViewForTesting
        let rowUTop = try #require(rail.rowViewsForTesting[uTop.id])
        let header1 = try #require(rail.groupHeaderViewsForTesting[group1.id])
        let rowG1a = try #require(rail.rowViewsForTesting[g1a.id])
        let rowG1b = try #require(rail.rowViewsForTesting[g1b.id])
        let sub1 = try #require(rail.subagentRowViewForTesting(tabID: g1b.id, subagentID: "s1"))
        let sub2 = try #require(rail.subagentRowViewForTesting(tabID: g1b.id, subagentID: "s2"))
        let header2 = try #require(rail.groupHeaderViewsForTesting[group2.id])
        let rowG2a = try #require(rail.rowViewsForTesting[g2a.id])

        // Ungrouped tab -> Group 1 header: 14
        #expect(stack.customSpacing(after: rowUTop) == 14)
        // Group 1 header -> first tab g1a: 0
        #expect(stack.customSpacing(after: header1) == 0)
        // Intra-group spacing unchanged: tab->tab = 2, tab->subagent = 1, subagent->subagent = 0
        #expect(stack.customSpacing(after: rowG1a) == 2)
        #expect(stack.customSpacing(after: rowG1b) == 1)
        #expect(stack.customSpacing(after: sub1) == 0)
        // Last view of expanded Group 1 (sub2) -> Group 2 header: 14
        #expect(stack.customSpacing(after: sub2) == 14)
        // Group 2 header -> first tab g2a: 0
        #expect(stack.customSpacing(after: header2) == 0)
        // Last view of expanded Group 2 (g2a) -> ungrouped uBottom: 14
        #expect(stack.customSpacing(after: rowG2a) == 14)

        // When uBottom joins Group 2 (arranged subviews order stays identical!), spacing after g2a updates 14 -> 2!
        store.moveTabToGroup(tabID: uBottom.id, groupID: group2.id)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(stack.customSpacing(after: rowG2a) == 2)

        // Removing uBottom from Group 2 restores spacing after g2a from 2 -> 14!
        store.removeTabFromGroup(tabID: uBottom.id)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(stack.customSpacing(after: rowG2a) == 14)

        // Collapsing Group 1 & Group 2: collapsed header -> next group / ungrouped tab is 14!
        store.selectTab(id: uBottom.id)
        store.setGroupCollapsed(id: group1.id, collapsed: true)
        store.setGroupCollapsed(id: group2.id, collapsed: true)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(stack.customSpacing(after: header1) == 14)
        #expect(stack.customSpacing(after: header2) == 14)
    }

    @Test("Theme switch updates group title colors immediately and all 4 cool colors achieve >= 4.5 contrast on all 6 built-in themes")
    func themeSwitchAndBuiltInContrastRatios() throws {
        // 1. Verify WCAG contrast >= 4.5 for all 4 cool colors across all 6 built-in themes' sidebar backgrounds.
        let builtInThemes = ThemeManager.embeddedFallbacks
        #expect(builtInThemes.count == 6)

        for theme in builtInThemes {
            for coolColor in TabGroupColor.autoAssignable {
                let fg = coolColor.color(for: theme)
                let ratio = fg.contrastRatio(with: theme.sidebarBackground)
                #expect(
                    ratio >= 4.5,
                    "\(coolColor.rawValue) (\(fg.hexRGB)) on \(theme.name) sidebar (\(theme.sidebarBackground.hexRGB)) contrast \(ratio) < 4.5"
                )
            }
            #expect(TabGroupColor.gray.color(for: theme) == theme.secondary)
        }

        // 2. Live theme switch updates existing TabGroupHeaderView title colors immediately.
        let (settings, tempDir) = try makeIsolatedGroupSettings()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TabStore(settings: settings) { GroupTestSession(profile: $0) }
        let tab = store.createTab(profile: .shell(workingDirectory: "/work/mewty"))
        let group = try #require(store.createGroup(forTabID: tab.id))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let header = try #require(controller.railView.groupHeaderViewsForTesting[group.id])

        for groupColor in TabGroupColor.allCases {
            store.setGroupColor(id: group.id, color: groupColor)

            controller.applyTheme(ThemeManager.fallbackNord, syncGhostty: false)
            #expect(header.titleTextField.textColor == groupColor.color(for: ThemeManager.fallbackNord).nsColor)

            controller.applyTheme(ThemeManager.fallbackPaper, syncGhostty: false)
            #expect(header.titleTextField.textColor == groupColor.color(for: ThemeManager.fallbackPaper).nsColor)
        }
    }
}

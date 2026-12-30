import AppKit
import Testing
@testable import MewtyCore

@Suite("Main Window")
@MainActor
struct MainWindowControllerTests {
    @Test("Shell foreground jobs are protected on tab, window and app close without changing status")
    func shellCloseProtection() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = MewtySettings(configFileURL: dir.appendingPathComponent("settings.json"))
        settings.update { $0.ignoreIdleAgentsOnClose = true }
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let tab = try #require(store.createTab(profile: .shell()) as? StubSession)
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        let input = Pipe()
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        tab.foregroundPID = process.processIdentifier
        var prompts: [String] = []
        controller.closeConfirmation.answer = { _, message, _ in
            prompts.append(message)
            return false
        }
        controller.closeActiveTab(nil)
        #expect(!controller.windowShouldClose(window))
        #expect(!controller.confirmApplicationTermination())
        #expect(prompts.count == 3)
        #expect(prompts.allSatisfy { $0.contains("running command") })
        #expect(tab.status == .idle)
        #expect(!tab.hasExited)
        settings.update { $0.confirmBeforeClosingActiveTabs = false }
        #expect(controller.windowShouldClose(window))
        settings.update { $0.confirmBeforeClosingActiveTabs = true }
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(controller.confirmApplicationTermination())
        #expect(prompts.count == 3)
    }

    @Test("A hidden sidebar defers row work and catches up on reveal, including Inbox")
    func hiddenSidebar() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = MewtySettings(configFileURL: dir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let first = try #require(store.createTab(profile: .shell()) as? StubSession)
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        controller.toggleSidebar(nil)
        let second = store.createTab(profile: .shell())
        store.renameTab(id: second.id, title: "New title")
        first.status = .waitingInput
        first.onChange?(first)
        #expect(controller.railView.visibleTabIDs == [first.id])
        #expect(controller.window?.title == "New title")
        controller.toggleSidebar(nil)
        #expect(controller.railView.visibleTabIDs == [first.id, second.id])
        controller.toggleSidebar(nil)
        controller.toggleInbox(nil)
        #expect(controller.railView.visibleTabIDs == [first.id])
    }

    @Test("A window for tabs that exist opens no other")
    func existingTabs() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings)
        }
        let existing = store.createTab(profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"))
        #expect(store.sessions.count == 1)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        #expect(store.sessions.count == 1)
        #expect(store.activeTabID == existing.id)
    }

    @Test("Reopening synchronizes the runtime and a Ghostty font reload immediately updates layout and preview")
    func reopenAndReloadFont() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("config")
        try "font-size = 13\n".write(to: config, atomically: true, encoding: .utf8)
        let settings = MewtySettings(configFileURL: dir.appendingPathComponent("settings.json"))
        let themes = ThemeManager(settings: settings, observeAccessibility: false)
        let runtime = GhosttyRuntime(settings: settings, themeManager: themes, userConfigFiles: [config], homeDirectory: dir)
        settings.update {
            $0.fontSize = 22
            $0.scrollbackLimitMB = 25
            $0.showDetailsPanelOnLaunch = true
            $0.sidebarWidth = 188
            $0.detailsPanelWidth = 220
        }
        _ = themes.selectTheme(named: "ink-mist")
        // Runtime updates independently of any open MainWindowController, before new terminals are created.
        #expect(runtime.currentTheme == ThemeManager.inkMist)
        #expect(runtime.readEffectiveRuntimeValues().fontSize == 22)
        #expect(runtime.readEffectiveRuntimeValues().scrollbackLimitBytes == 25_000_000)
        let store = TabStore(settings: settings, runtime: runtime) { StubSession(profile: $0) }
        let controller = MainWindowController(tabStore: store, runtime: runtime, themeManager: themes, settings: settings)
        defer { controller.close() }
        #expect(runtime.currentTheme == ThemeManager.inkMist)
        #expect(runtime.readEffectiveRuntimeValues().fontSize == 22)
        settings.update { $0.fontSize = nil }
        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 800, height: 600))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        #expect(controller.resolvedColumnsLayout.showsDetails)
        let preferences = SettingsWindowController(settings: settings, themeManager: themes, runtime: runtime, userDefaults: MemoryDefaults())
        defer { preferences.close() }
        preferences.selectSection(.appearance)
        let content = try #require(preferences.window?.contentView)
        #expect(labels(in: content).contains { $0.contains("13 pt") })
        try "font-size = 20\n".write(to: config, atomically: true, encoding: .utf8)
        controller.reloadConfiguration(nil)
        #expect(!controller.resolvedColumnsLayout.showsDetails)
        #expect(controller.prefersDetailsPanelVisible)
        preferences.syncPendingStateIfNeeded()
        #expect(labels(in: content).contains { $0.contains("20 pt") })
    }

    @Test("Zoom follows the selected surface as tabs change")
    func zoomedTabLayout() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = MewtySettings(configFileURL: dir.appendingPathComponent("settings.json"))
        settings.update {
            $0.fontSize = 13
            $0.showDetailsPanelOnLaunch = true
            $0.sidebarWidth = 188
            $0.detailsPanelWidth = 220
        }
        let runtime = GhosttyRuntime(settings: settings, userConfigFiles: [], homeDirectory: dir)
        let store = TabStore(settings: settings, runtime: runtime)
        let profile = TabLaunchProfile(agentKind: .shell, command: "/bin/cat", workingDirectory: dir.path)
        let normal = store.createTab(profile: profile)
        let zoomed = try #require(store.createTab(profile: profile) as? TerminalSession)
        let controller = MainWindowController(tabStore: store, runtime: runtime, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 800, height: 600))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        #expect(controller.resolvedColumnsLayout.showsDetails)
        #expect(zoomed.terminalView.performBindingAction("set_font_size:20"))
        #expect(!controller.resolvedColumnsLayout.showsDetails)
        store.selectTab(id: normal.id)
        #expect(controller.resolvedColumnsLayout.showsDetails)
        store.selectTab(id: zoomed.id)
        #expect(!controller.resolvedColumnsLayout.showsDetails)
        controller.resetFontSize(nil)
        #expect(controller.resolvedColumnsLayout.showsDetails)
    }

    @Test("Reloading the configuration applies a width edited on disk")
    func reloadedSidebarWidth() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings)
        }
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }

        try #"{"sidebarWidth": 228}"#.write(to: settings.configFileURL, atomically: true, encoding: .utf8)
        controller.reloadConfiguration(nil)
        #expect(settings.values.sidebarWidth == 228)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        #expect(abs(controller.railView.frame.width - 228) < 1.5)
    }

    @Test("The header of the terminal has no divider")
    func headerWithoutDivider() {
        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        stage.layoutSubtreeIfNeeded()
        #expect(!stage.headerView.subviews.contains { $0.frame.height == 1 && $0.frame.width > 100 })
    }

    @Test("⌘⇧[ from the first of 30 tabs at 360pt window height scrolls the last tab into visible rail bounds and background updates preserve scroll")
    func lastTabShortcutScrollsIntoVisibleRailAt360ptHeight() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let sessions = (1 ... 30).map { i in
            store.createTab(profile: .shell(workingDirectory: "/tmp/tab-\(i)")) as! StubSession
        }
        store.selectTab(id: sessions[0].id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 900, height: 360))
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        // The tab before the first one is the last -> must select tab 30 AND scroll it into the rail's visible rect!
        controller.selectPreviousTab(nil)
        window.contentView?.layoutSubtreeIfNeeded()

        let lastSession = try #require(sessions.last)
        #expect(store.activeTabID == lastSession.id)
        let lastRow = try #require(controller.railView.rowViewsByID[lastSession.id])
        let docView = try #require(controller.railView.scrollView.documentView)
        let rowRectInDoc = lastRow.convert(lastRow.bounds, to: docView)
        let visibleRect = controller.railView.scrollView.contentView.documentVisibleRect
        #expect(visibleRect.origin.y > 0)
        #expect(visibleRect.intersects(rowRectInDoc))

        // Background metadata update on tab 1 must NOT reset rail scroll position back to top!
        let originBefore = controller.railView.scrollView.contentView.bounds.origin.y
        sessions[0].status = .running
        sessions[0].onChange?(sessions[0])
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(abs(controller.railView.scrollView.contentView.bounds.origin.y - originBefore) < 2)
    }

    @Test("Locate-first navigation expands collapsed group & subagent tree, exits Inbox when filtered, and clears finished failures while keeping waiting items")
    func locateFirstNavigationForNotificationsShortcutAndPalette() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { StubSession(profile: $0) }

        let tab1 = store.createTab(profile: .shell(workingDirectory: "/tmp/one")) as! StubSession
        let tab2 = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/two")) as! StubSession
        tab2.status = .idle
        tab2.hasCompletedTurn = true
        tab2.subagents = [
            SubagentNode(id: "rev", name: "Reviewer", task: "Approve PR?", state: .waitingInput),
        ]
        tab2.isSubagentTreeExpanded = false

        let tab3 = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/three")) as! StubSession
        tab3.status = .idle
        tab3.hasCompletedTurn = true
        tab3.subagents = [
            SubagentNode(id: "bld", name: "Builder", task: "Compile failed", state: .failed(seen: false)),
        ]
        tab3.isSubagentTreeExpanded = false

        let group2 = try #require(store.createGroup(forTabID: tab2.id))
        store.toggleGroupCollapsed(id: group2.id)
        store.selectTab(id: tab1.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        // 1. ⌘⇧U jumps to tab2 + Reviewer subagent, expanding both collapsed group and subagent tree;
        //    because Reviewer is still waiting input, tab2 remains in attention!
        controller.selectNextWaitingTab(nil)
        #expect(store.activeTabID == tab2.id)
        #expect(store.selectedSubagentID == "rev")
        #expect(tab2.isSubagentTreeExpanded == true)
        #expect(store.group(forTabID: tab2.id)?.isCollapsed == false)
        #expect(TabStore.sessionAttention(tab2)?.reason == .subagentWaiting(subagentID: "rev", name: "Reviewer", detail: "Approve PR?"))

        // 2. Notification click on tab3 + Builder (finished failed subagent) expands tree and clears unread failure!
        controller.navigateToNotificationTarget(tabID: tab3.id, subagentID: "bld")
        #expect(store.activeTabID == tab3.id)
        #expect(store.selectedSubagentID == "bld")
        #expect(tab3.isSubagentTreeExpanded == true)
        #expect(TabStore.sessionAttention(tab3) == nil)

        // 3. In Inbox mode, jumping to tab1 (filtered out) or creating a new tab exits Inbox & reveals target!
        controller.railView.setInboxMode(true)
        #expect(controller.railView.isInboxMode == true)
        #expect(!controller.railView.containsVisibleEntry(tabID: tab1.id))
        controller.executeQuickSwitcherAction(.selectTab(tab1.id))
        #expect(controller.railView.isInboxMode == false)
        #expect(controller.railView.containsVisibleEntry(tabID: tab1.id))

        controller.railView.setInboxMode(true)
        controller.newTab(nil)
        #expect(controller.railView.isInboxMode == false)
        let newlyCreated = try #require(store.activeTabID)
        #expect(controller.railView.containsVisibleEntry(tabID: newlyCreated))
    }

    @Test("WindowColumnsLayout allocates terminal-first space across 560pt, 188/220pt, 240/300pt, and large fonts without polluting user panel preferences")
    func terminalFirstColumnAllocationAndAutoRestore() throws {
        // Pure solver checks:
        let defaultMin = WindowColumnsLayout.minimumTerminalWidth(forFontPointSize: 13)
        #expect(defaultMin >= 320)

        // 560pt width with default 188 / 220 -> Details auto-collapses first, Sidebar stays, terminal never crushed to ~150pt!
        let narrowDefault = WindowColumnsLayout.resolve(
            availableWidth: 560,
            wantSidebar: true,
            preferredSidebarWidth: 188,
            wantDetails: true,
            preferredDetailsWidth: 220,
            hasSidebarDivider: true,
            hasDetailsDivider: true,
            minTerminalWidth: defaultMin
        )
        #expect(narrowDefault.showsDetails == false)
        #expect(narrowDefault.showsSidebar == true)
        #expect(narrowDefault.terminalWidth >= defaultMin)

        // 560pt width with max 240 / 300 -> BOTH Details and Sidebar auto-collapse, zero overflow!
        let narrowMax = WindowColumnsLayout.resolve(
            availableWidth: 560,
            wantSidebar: true,
            preferredSidebarWidth: 240,
            wantDetails: true,
            preferredDetailsWidth: 300,
            hasSidebarDivider: true,
            hasDetailsDivider: true,
            minTerminalWidth: defaultMin
        )
        #expect(narrowMax.showsDetails == false)
        #expect(narrowMax.showsSidebar == false)
        #expect(narrowMax.terminalWidth == 560)

        // Large font (20pt) at 800pt width -> Details auto-collapses first; at 700pt -> both auto-collapse.
        let largeFontMin = WindowColumnsLayout.minimumTerminalWidth(forFontPointSize: 20)
        #expect(largeFontMin > defaultMin)
        let largeFont800 = WindowColumnsLayout.resolve(
            availableWidth: 800,
            wantSidebar: true,
            preferredSidebarWidth: 188,
            wantDetails: true,
            preferredDetailsWidth: 220,
            hasSidebarDivider: true,
            hasDetailsDivider: true,
            minTerminalWidth: largeFontMin
        )
        #expect(largeFont800.showsDetails == false)
        #expect(largeFont800.showsSidebar == true)
        #expect(largeFont800.terminalWidth >= largeFontMin)

        // Live MainWindowController resize auto-collapses Details -> Sidebar and auto-restores on widen
        // WITHOUT mutating user's manual sidebar/details preferences!
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update {
            $0.sidebarWidth = 240
            $0.detailsPanelWidth = 300
            $0.showSidebarOnLaunch = true
            $0.showDetailsPanelOnLaunch = true
        }
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)

        window.setContentSize(NSSize(width: 1120, height: 720))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        #expect(controller.resolvedColumnsLayout.showsSidebar == true)
        #expect(controller.resolvedColumnsLayout.showsDetails == true)

        // Narrow to 560pt -> both auto-collapse, yet user preferences remain intact!
        window.setContentSize(NSSize(width: 560, height: 360))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        #expect(controller.resolvedColumnsLayout.showsDetails == false)
        #expect(controller.resolvedColumnsLayout.showsSidebar == false)
        #expect(controller.resolvedColumnsLayout.terminalWidth >= 558)
        #expect(controller.prefersSidebarVisible == true)
        #expect(controller.prefersDetailsPanelVisible == true)

        // Widen back to 1120pt -> both panels automatically restore!
        window.setContentSize(NSSize(width: 1120, height: 720))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        #expect(controller.resolvedColumnsLayout.showsSidebar == true)
        #expect(controller.resolvedColumnsLayout.showsDetails == true)
    }

    @Test("newTab inherits active tab group and working directory policy cleanly")
    func newTabInheritsGroupAndWorkingDirectory() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update { $0.workingDirectoryMode = .inheritActiveTab }

        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let first = store.createTab(profile: .shell(workingDirectory: "/tmp/workspace-a")) as! StubSession
        first.resolvedWorkingDirectory = "/tmp/workspace-a/sub"
        let group = try #require(store.createGroup(forTabID: first.id))

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }

        controller.newTab(nil)
        #expect(store.sessions.count == 2)
        let second = try #require(store.activeSession)
        #expect(second.workingDirectory == "/tmp/workspace-a/sub")
        #expect(store.group(forTabID: second.id)?.id == group.id)
    }

    @Test("Narrow window panel commands always show the opened panel, let the other side give way, and reset on resize")
    func narrowWindowPanelButtonsKeepOpenedPanelAndRestoreOnResize() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update {
            $0.sidebarWidth = 188
            $0.detailsPanelWidth = 220
            $0.fontSize = 13
            $0.showSidebarOnLaunch = true
            $0.showDetailsPanelOnLaunch = false
        }

        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)

        func resize(width: CGFloat, height: CGFloat = 600) {
            window.setContentSize(NSSize(width: width, height: height))
            window.contentView?.layoutSubtreeIfNeeded()
            controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        }

        // Row 1: 13 pt, width 756 -> Details › Info -> Details shows, left rail gives way.
        resize(width: 756)
        #expect(controller.resolvedColumnsLayout.showsSidebar == true)
        #expect(controller.resolvedColumnsLayout.showsDetails == false)
        controller.showDetailsInfo(nil)
        #expect(controller.resolvedColumnsLayout.showsDetails == true)
        #expect(controller.resolvedColumnsLayout.showsSidebar == false)

        // Row 2: Same width -> hide Details -> left rail returns.
        controller.toggleDetailsPanel(nil)
        #expect(controller.resolvedColumnsLayout.showsDetails == false)
        #expect(controller.resolvedColumnsLayout.showsSidebar == true)

        // Row 5: After opening Details at 756, changing window width returns to "collapse Details first, then left rail".
        controller.showDetailsInfo(nil)
        #expect(controller.resolvedColumnsLayout.showsDetails == true)
        #expect(controller.resolvedColumnsLayout.showsSidebar == false)
        resize(width: 758)
        #expect(controller.resolvedColumnsLayout.showsDetails == false)
        #expect(controller.resolvedColumnsLayout.showsSidebar == true)
        resize(width: 756)
        #expect(controller.resolvedColumnsLayout.showsDetails == false)
        #expect(controller.resolvedColumnsLayout.showsSidebar == true)

        // Row 3: 18 pt, width 640 (both panels preferred & auto-collapsed) -> ⌘\ shows left rail; widening restores both.
        let settings18 = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings-18.json"))
        settings18.update {
            $0.sidebarWidth = 188
            $0.detailsPanelWidth = 220
            $0.fontSize = 18
            $0.showSidebarOnLaunch = true
            $0.showDetailsPanelOnLaunch = true
        }
        let store18 = TabStore(settings: settings18) { StubSession(profile: $0) }
        let controller18 = MainWindowController(tabStore: store18, settings: settings18)
        defer { controller18.close() }
        let window18 = try #require(controller18.window)

        func resize18(width: CGFloat, height: CGFloat = 600) {
            window18.setContentSize(NSSize(width: width, height: height))
            window18.contentView?.layoutSubtreeIfNeeded()
            controller18.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window18))
        }

        resize18(width: 640)
        #expect(controller18.resolvedColumnsLayout.showsSidebar == false)
        #expect(controller18.resolvedColumnsLayout.showsDetails == false)

        controller18.toggleSidebar(nil)
        #expect(controller18.resolvedColumnsLayout.showsSidebar == true)
        #expect(controller18.resolvedColumnsLayout.showsDetails == false)

        resize18(width: 1100)
        #expect(controller18.resolvedColumnsLayout.showsSidebar == true)
        #expect(controller18.resolvedColumnsLayout.showsDetails == true)

        // Row 4: 18 pt, width 640, left rail hidden -> ⌘⇧I shows left rail and enters Inbox.
        resize18(width: 640)
        #expect(controller18.resolvedColumnsLayout.showsSidebar == false)
        #expect(controller18.railView.isInboxMode == false)

        controller18.toggleInbox(nil)
        #expect(controller18.resolvedColumnsLayout.showsSidebar == true)
        #expect(controller18.railView.isInboxMode == true)
    }

    /// Glass themes have a clear window, so any strip that no column covers shows the desktop
    /// and leaves the terminal with square corners inside the window.
    @Test("The terminal reaches the window edge on each side without a panel", arguments: ["One Dark", "Ink Mist"])
    func terminalFillsTheSpaceOfHiddenPanels(themeName: String) throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update {
            $0.selectedThemeName = themeName
            $0.sidebarWidth = 188
            $0.detailsPanelWidth = 220
            $0.showSidebarOnLaunch = true
            $0.showDetailsPanelOnLaunch = false
        }
        let themes = ThemeManager(settings: settings, observeAccessibility: false, accessibilityOptionsProvider: { .standard })
        #expect(themes.activeTheme.name == themeName)
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let controller = MainWindowController(tabStore: store, themeManager: themes, settings: settings)
        defer { controller.close() }
        let content = try #require(controller.window?.contentView)

        func expectColumns(sidebar: Bool, details: Bool, _ comment: Comment) {
            content.layoutSubtreeIfNeeded()
            let layout = controller.resolvedColumnsLayout
            #expect(layout.showsSidebar == sidebar, comment)
            #expect(layout.showsDetails == details, comment)
            #expect(content.bounds.width == 1120, comment)
            #expect(controller.stageView.frame.width == layout.terminalWidth, comment)
            if sidebar {
                #expect(controller.railView.frame.minX == 0, comment)
                #expect(controller.railView.frame.width == 188, comment)
            } else {
                #expect(controller.stageView.frame.minX == 0, comment)
            }
            if details {
                #expect(controller.detailsPanelView.frame.maxX == content.bounds.maxX, comment)
                #expect(controller.detailsPanelView.frame.width == 220, comment)
            } else {
                #expect(controller.stageView.frame.maxX == content.bounds.maxX, comment)
            }
        }

        expectColumns(sidebar: true, details: false, "at launch")
        controller.toggleDetailsPanel(nil)
        expectColumns(sidebar: true, details: true, "Details opened")
        controller.toggleSidebar(nil)
        expectColumns(sidebar: false, details: true, "sidebar hidden")
        controller.toggleDetailsPanel(nil)
        expectColumns(sidebar: false, details: false, "both hidden")
        controller.toggleSidebar(nil)
        expectColumns(sidebar: true, details: false, "sidebar back")
    }

    @Test("Menu commands reach the controller, not methods of NSWindow with the same name")
    func menuCommandsAreNotTakenByTheWindow() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let first = store.createTab(profile: .shell(workingDirectory: "/tmp/a"))
        let second = store.createTab(profile: .shell(workingDirectory: "/tmp/b"))
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let window = try #require(controller.window)
        store.selectTab(id: first.id)

        #expect(window.tryToPerform(#selector(MainWindowController.selectNextTab(_:)), with: nil))
        #expect(store.activeTabID == second.id)
        #expect(window.tryToPerform(#selector(MainWindowController.selectPreviousTab(_:)), with: nil))
        #expect(store.activeTabID == first.id)
        #expect(window.tryToPerform(#selector(MainWindowController.toggleSidebar(_:)), with: nil))
        #expect(!controller.resolvedColumnsLayout.showsSidebar)

        for command in PaletteCommand.allCases {
            #expect(!NSWindow.instancesRespond(to: command.selector), "NSWindow takes \(command.selector)")
        }
    }

    @Test("The number on a tab is the shortcut that goes to it, and tabs after the ninth have none")
    func tabNumbersAreTheirShortcuts() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        for i in 1 ... 12 { store.createTab(profile: .shell(workingDirectory: "/tmp/tab-\(i)")) }
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let hints = QuickSwitcherSearchEngine.buildCatalog(snapshots: store.snapshots).filter { $0.category == .tab }.map(\.shortcutHint)

        for (index, session) in store.sessions.enumerated() {
            let slot = index + 1, hasShortcut = slot <= 9
            #expect(controller.railView.rowViewsByID[session.id]?.indexTextField.stringValue == (hasShortcut ? "\(slot)" : ""))
            #expect(hints[index] == (hasShortcut ? "⌘\(slot)" : nil))
            if hasShortcut {
                controller.selectTabShortcut(slot: slot)
                #expect(store.activeTabID == session.id)
            }
        }
    }

    @Test("Background single-tab updates refresh the target row, collapsed group header, and Inbox cleanly")
    func singleTabRailFastPath() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = MewtySettings(configFileURL: dir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { StubSession(profile: $0) }
        let active = try #require(store.createTab(profile: .shell(workingDirectory: "/tmp/active")) as? StubSession)
        let bg = try #require(store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/bg")) as? StubSession)
        let grouped = try #require(store.createTab(profile: .agent(.pi, workingDirectory: "/tmp/grouped")) as? StubSession)
        let group = try #require(store.createGroup(forTabID: grouped.id))
        store.toggleGroupCollapsed(id: group.id)
        store.selectTab(id: active.id)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        let activeRowBefore = controller.railView.rowViewsByID[active.id]
        let bgRowBefore = controller.railView.rowViewsByID[bg.id]

        // Background visible tab changes title & status -> updates in place reusing the exact row.
        bg.customTitle = "Background Task"
        bg.status = .waitingInput
        bg.onChange?(bg)
        #expect(controller.railView.rowViewsByID[bg.id] === bgRowBefore)
        #expect(controller.railView.rowViewsByID[active.id] === activeRowBefore)
        #expect(controller.railView.rowViewsByID[bg.id]?.titleTextField.stringValue.contains("Background Task") == true)
        #expect(controller.railView.inboxButton.showsBadgeDot == true)

        // Collapsed group member changes status -> group header updates without expanding rows.
        grouped.status = .running
        grouped.onChange?(grouped)
        #expect(controller.railView.rowViewsByID[grouped.id] == nil)
        #expect(controller.railView.groupHeaderViewsByID[group.id] != nil)

        // Switching to Inbox mode still reflects the waiting tab properly.
        controller.toggleInbox(nil)
        #expect(controller.railView.visibleTabIDs == [bg.id])
    }
}

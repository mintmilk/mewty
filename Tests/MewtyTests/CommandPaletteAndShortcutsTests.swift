import AppKit
import Foundation
import Testing
@testable import MewtyCore

@Suite("Ghostty-Aligned Shortcuts, Command Palette & Lifecycle Hygiene")
struct CommandPaletteAndShortcutsTests {
    // MARK: - 1. Ghostty Keybind Parity & Zero Diagnostics

    @Test("GhosttyConfigLoader aligns with Ghostty defaults: preserves ⌘K clear_screen and validates all host unbinds with 0 diagnostics")
    @MainActor
    func ghosttyKeybindAlignmentAndZeroDiagnostics() {
        // Ensure libghostty is initialized before live config validation.
        _ = GhosttyRuntime.shared

        let unbinds = Set(GhosttyConfigLoader.hostUnboundKeybinds)

        // Ghostty terminal-native keys MUST remain bound in Ghostty (NOT unbound!).
        #expect(!unbinds.contains("super+k=unbind"))
        #expect(!unbinds.contains("super+c=unbind"))
        #expect(!unbinds.contains("super+v=unbind"))
        #expect(!unbinds.contains("super+a=unbind"))
        #expect(!unbinds.contains("super+=unbind"))
        #expect(!unbinds.contains("super+-=unbind"))
        #expect(!unbinds.contains("super+0=unbind"))

        // Ghostty app/palette/tab shortcuts owned by Mewty MUST be unbound cleanly.
        #expect(unbinds.contains("super+shift+p=unbind"))
        #expect(unbinds.contains("super+9=unbind"))
        #expect(unbinds.contains("super+digit_1=unbind"))
        #expect(unbinds.contains("super+digit_8=unbind"))
        #expect(unbinds.contains("ctrl+tab=unbind"))
        #expect(unbinds.contains("ctrl+shift+tab=unbind"))
        #expect(unbinds.contains("super+shift+,=unbind"))
        #expect(unbinds.contains("super+shift+w=unbind"))
        #expect(unbinds.contains("super+ctrl+f=unbind"))

        #expect(unbinds == [
            "super+t=unbind", "super+shift+t=unbind", "super+w=unbind", "super+shift+w=unbind", "super+n=unbind",
            "super+q=unbind", "super+shift+p=unbind", "super+1=unbind", "super+2=unbind", "super+3=unbind",
            "super+4=unbind", "super+5=unbind", "super+6=unbind", "super+7=unbind", "super+8=unbind",
            "super+9=unbind", "super+digit_1=unbind", "super+digit_2=unbind", "super+digit_3=unbind", "super+digit_4=unbind",
            "super+digit_5=unbind", "super+digit_6=unbind", "super+digit_7=unbind", "super+digit_8=unbind", "super+digit_9=unbind",
            "super+shift+[=unbind", "super+shift+]=unbind", "ctrl+tab=unbind", "ctrl+shift+tab=unbind", "super+shift+e=unbind",
            "super+shift+r=unbind", "super+shift+i=unbind", "super+backslash=unbind", "super+shift+u=unbind", "super+,=unbind",
            "super+shift+,=unbind", "super+ctrl+f=unbind",
        ])

        // Validate every generated default + unbind line against real GhosttyKit C API.
        let built = GhosttyConfigLoader.buildMergedConfig(userFiles: [])
        let diagnostics = GhosttyConfigLoader.validateWithGhostty(built.mergedConfig)
        #expect(diagnostics.isEmpty, "Unexpected Ghostty diagnostics: \(diagnostics)")
    }

    @Test("GhosttyRuntime.reloadUserConfiguration hot-reloads without diagnostics")
    @MainActor
    func runtimeReloadConfigurationSucceeds() {
        let ok = GhosttyRuntime.shared.reloadUserConfiguration()
        #expect(ok == true)
        #expect(GhosttyRuntime.shared.controller.lastConfigurationIssue == nil)
    }

    // MARK: - 2. Ghostty ⌘1–8 + ⌘9 Last Tab & ⌘⇧U Waiting Subagent Jump

    @Test("selectTabShortcut implements Ghostty goto_tab:1..8 and ⌘9 last_tab, and ⌘⇧U finds waiting subagents")
    @MainActor
    func ghosttyTabSlotShortcutsAndWaitingSubagentJump() {
        let store = TabStore { StubSession(profile: $0) }
        let created = (1 ... 10).map { store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/tab-\($0)")) as! StubSession }

        // ⌘1 -> Tab 1, ⌘8 -> Tab 8, ⌘9 -> Tab 10 (last_tab, matching Ghostty!)
        store.selectTabShortcut(slot: 1)
        #expect(store.activeTabID == created[0].id)

        store.selectTabShortcut(slot: 8)
        #expect(store.activeTabID == created[7].id)

        store.selectTabShortcut(slot: 9)
        #expect(store.activeTabID == created[9].id)

        // Tab 4 is `.running` itself, but hosts a `.waitingInput` subagent -> `⌘⇧U` jumps right to it!
        created[3].status = .running
        created[3].subagents = [
            SubagentNode(id: "sub-wait", name: "Explore", task: "Need confirmation", state: .waitingInput),
        ]
        // Tab 6 hosts an errored subagent -> `⌘⇧U` also cycles to it and skips the currently active waiting tab!
        created[5].status = .idle
        created[5].subagents = [
            SubagentNode(id: "sub-err", name: "Builder", task: "Build failed", state: .failed(seen: false)),
        ]
        store.selectTabShortcut(slot: 1)
        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == created[3].id)
        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == created[5].id)
    }

    // MARK: - 3. QuickSwitcherSearchEngine (⌘⇧P Command Palette & Quick Switcher)

    @Test("QuickSwitcherSearchEngine ranks attention items by priority, supports ! Needs Attention with legacy waiting aliases, and drops misleading active-directory launch copy")
    func searchEngineModesAndFuzzyRanking() {
        let tab1 = UUID()
        let tab2 = UUID()
        let tab3 = UUID()
        let snapshots = [
            TabSnapshot(
                id: tab1,
                displayTitle: "Mewty · claude",
                projectName: "Mewty",
                workingDirectory: "/Users/dev/Mewty",
                gitBranch: "main",
                agentKind: .claude,
                status: .running,
                subagents: [
                    SubagentNode(id: "s1", name: "Explore", task: "Audit Ghostty shortcuts", state: .waitingInput),
                    SubagentNode(id: "s2", name: "Tester", task: "Run suite", state: .done),
                    SubagentNode(id: "s3", name: "Builder", task: "Compile error", state: .failed(seen: false)),
                ],
                isSubagentTreeExpanded: true,
                isActive: true
            ),
            TabSnapshot(
                id: tab2,
                displayTitle: "Backend API",
                projectName: "api-server",
                workingDirectory: "/Users/dev/api-server",
                gitBranch: "feat/auth",
                agentKind: .pi,
                status: .waitingInput,
                subagents: [],
                isSubagentTreeExpanded: true,
                isActive: false
            ),
            TabSnapshot(
                id: tab3,
                displayTitle: "Docs · agy",
                projectName: "docs",
                workingDirectory: "/Users/dev/docs",
                agentKind: .agy,
                status: .idle,
                hasUnreadNotification: true,
                hasCompletedTurn: true,
                subagents: [],
                isSubagentTreeExpanded: true,
                isActive: false
            ),
        ]

        let catalog = QuickSwitcherSearchEngine.buildCatalog(snapshots: snapshots, defaultAgent: .claude)

        // 1. Default (empty query) floats attention items to the top in priority order:
        //    main waiting (`Backend API`) -> subagent intervention (`Explore`, `Builder`) -> unread (`Docs · agy`).
        let defaultResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "")
        #expect(defaultResults.count >= 10)
        #expect(defaultResults.prefix(4).allSatisfy { $0.needsAttention })
        #expect(defaultResults[0].action == .selectTab(tab2))

        // 2. `!` prefix filters strictly to Needs Attention items in priority order (including unread completions,
        //    which keep green `.completed` indicator rather than being mislabeled as Waiting).
        let attentionOnly = QuickSwitcherSearchEngine.filter(items: catalog, query: "!")
        #expect(attentionOnly.count == 4)
        #expect(attentionOnly.map(\.indicator) == [
            .tab(.attention),
            .subagent(.waitingInput),
            .subagent(.failed(seen: false)),
            .tab(.completed),
        ])

        // Legacy search aliases ("waiting" / "status:waiting") still surface Needs Attention command & items!
        let legacyWaitingCmd = QuickSwitcherSearchEngine.filter(items: catalog, query: "> waiting")
        #expect(legacyWaitingCmd.contains { $0.action == .runCommand(.nextWaitingTab) && $0.title == "Next Tab Needing Attention" })
        let legacyStatusQuery = QuickSwitcherSearchEngine.filter(items: catalog, query: "status:waiting")
        #expect(legacyStatusQuery.contains { $0.action == .selectTab(tab2) })

        // Launch items must NEVER unconditionally promise "active directory" or "current directory".
        let launchItems = catalog.filter { $0.category == .launch }
        #expect(!launchItems.isEmpty)
        for item in launchItems {
            let sub = (item.subtitle ?? "").lowercased()
            #expect(!sub.contains("active directory"))
            #expect(!sub.contains("current directory"))
        }

        // 3. `>` prefix filters strictly to commands & launchers (Command Palette mode).
        let commandsOnly = QuickSwitcherSearchEngine.filter(items: catalog, query: "> clear")
        #expect(commandsOnly.first?.action == .runCommand(.clearScreen))
        #expect(commandsOnly.first?.shortcutHint == "⌘K")
        #expect(commandsOnly.allSatisfy { $0.category == .command || $0.category == .launch })

        let zoomInResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "> increase font")
        #expect(zoomInResults.first?.shortcutHint == "⌘=")

        // Exact subtitle token (`feat/auth`) ranks Backend API at the top.
        let branchResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "feat/auth")
        #expect(branchResults.first?.action == .selectTab(tab2))

        // 4. Fuzzy search finds Reload Configuration (`⌘⇧,`), subagent by task, and agent launchers.
        let reloadResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "relcfg")
        #expect(reloadResults.contains { $0.action == .runCommand(.reloadConfig) && $0.shortcutHint == "⌘⇧," })

        let subResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "audit ghostty")
        #expect(subResults.first?.action == .selectSubagent(tabID: tab1, subagentID: "s1"))

        let launchPi = QuickSwitcherSearchEngine.filter(items: catalog, query: "new pi")
        #expect(launchPi.first?.action == .launchTab(.agent(.pi)))
    }

    @Test("QuickSwitcherPanel preserves selected item ID and scroll anchor on background refreshCatalog, resetting scroll only on query edits")
    @MainActor
    func palettePreservesSelectionAndScrollOnBackgroundRefresh() throws {
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        defer { host.close() }

        var snapshots: [TabSnapshot] = (1 ... 24).map { idx in
            TabSnapshot(
                id: UUID(),
                displayTitle: "project-\(idx)",
                projectName: "project-\(idx)",
                workingDirectory: "/tmp/project-\(idx)",
                agentKind: .shell,
                status: .idle,
                subagents: [],
                isSubagentTreeExpanded: true,
                isActive: idx == 1
            )
        }
        let targetTab = snapshots[16]

        let panel = QuickSwitcherPanel(theme: ThemeManager.fallbackOneDark)
        var selectedActions: [QuickSwitcherAction] = []
        panel.onSelectAction = { selectedActions.append($0) }

        panel.present(snapshots: snapshots, defaultAgent: .claude, theme: ThemeManager.fallbackOneDark, in: host)
        defer { panel.dismiss(restoreParentFocus: false) }

        // Move selection down to page 2 (row 16 -> `project-17`).
        for _ in 0 ..< 16 {
            panel.moveSelection(by: 1)
        }
        let expectedID = "tab:\(targetTab.id.uuidString)"
        #expect(panel.selectedItemID == expectedID)
        let scrollBefore = panel.scrollOriginY
        #expect(scrollBefore > 0)

        // Background metadata change arrives on tab 1 -> refreshCatalog must NOT reset scroll to top or lose selection!
        snapshots[0] = TabSnapshot(
            id: snapshots[0].id,
            displayTitle: "project-1",
            projectName: "project-1",
            workingDirectory: "/tmp/project-1",
            agentKind: .claude,
            status: .running,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        panel.refreshCatalog(snapshots: snapshots, defaultAgent: .claude)

        #expect(panel.selectedItemID == expectedID)
        #expect(abs(panel.scrollOriginY - scrollBefore) < 2)

        // Confirming selection executes the exact visible item on page 2.
        panel.confirmSelection()
        #expect(selectedActions == [.selectTab(targetTab.id)])

        // Re-open, scroll down, then edit query -> explicit user query change resets scroll to top.
        panel.present(snapshots: snapshots, defaultAgent: .claude, theme: ThemeManager.fallbackOneDark, in: host)
        for _ in 0 ..< 16 {
            panel.moveSelection(by: 1)
        }
        #expect(panel.scrollOriginY > 0)
        panel.applyQuery("project-1")
        #expect(panel.scrollOriginY == 0)
    }

    // MARK: - 4. End-to-End QuickSwitcherPanel, Occlusion & Deinit Hygiene

    @Test("MainWindowController executes Command Palette actions (launch agent, expand subagent, toggle sidebar) and pauses rendering when occluded")
    @MainActor
    func commandPaletteIntegrationAndWindowOcclusion() throws {
        let store = TabStore { StubSession(profile: $0) }
        let controller = MainWindowController(tabStore: store)
        defer { controller.close() }

        let first = try #require(store.sessions.first as? StubSession)
        first.subagents = [SubagentNode(id: "sub-1", name: "Explore", state: .running)]
        first.isSubagentTreeExpanded = false

        // 1. Toggle Command Palette on & off
        controller.toggleCommandPalette(nil)
        #expect(controller.quickSwitcher?.isVisible == true)
        controller.toggleCommandPalette(nil)
        #expect(controller.quickSwitcher?.isVisible == false)

        // Every unified PaletteCommand descriptor selector resolves cleanly on MainWindowController.
        for cmd in PaletteCommand.allCases {
            #expect(controller.responds(to: cmd.selector), "Missing selector \(cmd.selector) for \(cmd)")
        }

        // 2. Selecting a subagent via palette activates parent tab and expands its collapsed tree!
        controller.executeQuickSwitcherAction(.selectSubagent(tabID: first.id, subagentID: "sub-1"))
        #expect(store.activeTabID == first.id)
        #expect(first.isSubagentTreeExpanded == true)

        // 3. Launching Pi via palette creates a new Pi tab
        controller.executeQuickSwitcherAction(.launchTab(.agent(.pi)))
        #expect(store.sessions.count == 2)
        #expect(store.activeSession?.agentKind == .pi)

        // 4. Running reloadConfig command succeeds without error
        controller.executeQuickSwitcherAction(.runCommand(.reloadConfig))
        #expect(GhosttyRuntime.shared.controller.lastConfigurationIssue == nil)

        // 5. Window miniaturization pauses stage rendering & dismisses palette; deminiaturization restores it.
        controller.toggleCommandPalette(nil)
        #expect(controller.quickSwitcher?.isVisible == true)
        let window = try #require(controller.window)
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        #expect(controller.stageView.isWindowOccluded == true)
        #expect(controller.quickSwitcher?.isVisible == false)

        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        #expect(controller.stageView.isWindowOccluded == false)
    }

    @Test("TabStore, TerminalSession, MewtyTerminalView, and QuickSwitcherPanel deallocate cleanly with zero retain cycles")
    @MainActor
    func zeroRetainCyclesOnTeardown() {
        weak var weakStore: TabStore?
        weak var weakSession: TerminalSession?
        weak var weakView: MewtyTerminalView?
        weak var weakPalette: QuickSwitcherPanel?

        autoreleasepool {
            let store = TabStore { profile in
                TerminalSession(profile: TabLaunchProfile(
                    agentKind: profile.agentKind,
                    command: "/bin/cat",
                    workingDirectory: profile.workingDirectory
                ))
            }
            let session = store.createTab(profile: .shell()) as! TerminalSession
            let palette = QuickSwitcherPanel()

            weakStore = store
            weakSession = session
            weakView = session.terminalView
            weakPalette = palette

            palette.applyQuery("claude")
            palette.dismiss()
            store.terminateAll()
        }

        #expect(weakStore == nil)
        #expect(weakSession == nil)
        #expect(weakView == nil)
        #expect(weakPalette == nil)
    }

    @Test("Shortcuts are written the way menus show them, and no two are the same")
    func shortcutSymbols() {
        #expect(Shortcut.commandPalette.description == "⌘⇧P")
        #expect(Shortcut.toggleFullScreen.description == "⌘⌃F")
        #expect(Shortcut.cycleTabsBackward.description == "⌃⇧⇥")
        #expect(Shortcut.toggleSidebar.description == "⌘\\")
        #expect(KeyCombination.goToTab(9).description == "⌘9")

        let all = Shortcut.allCases.map(\.keys) + KeyCombination.tabSlots.map(KeyCombination.goToTab)
        #expect(Set(all.map(\.description)).count == all.count)

        let listed = SettingsShortcutsRegistry.groups(settings: MewtySettingsValues()).flatMap(\.entries).map(\.shortcut)
        #expect(listed == [
            "⌘⇧P", "⌘T / ⌘N", "⌘⇧T", "⌘W / ⌘⇧W", "⌘1 – ⌘8", "⌘9", "⌘⇧[ / ⌘⇧]", "⌃⇥ / ⌃⇧⇥", "⌘⇧U",
            "⌘K", "⌘= / ⌘- / ⌘0", "⌘↑ / ⌘↓", "⌘⇧,", "⌘⌃F",
            "⌘\\", "⌘⇧E", "⌘⇧I", "⌘⇧R", "⌘,",
        ])
    }

    @Test("The palette stays on the screen when its window does not")
    @MainActor
    func paletteStaysOnScreen() {
        if let mainScreen = NSScreen.main ?? NSScreen.screens.first {
            let offscreenParent = NSWindow(
                contentRect: NSRect(
                    x: mainScreen.visibleFrame.minX - 2000,
                    y: mainScreen.visibleFrame.minY - 2000,
                    width: 600,
                    height: 400
                ),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            // With several displays, the system may move the window to another one.
            let visible = (offscreenParent.screen ?? mainScreen).visibleFrame
            let palette = QuickSwitcherPanel()
            palette.present(
                snapshots: [],
                defaultAgent: .claude,
                theme: ThemeManager.fallbackOneDark,
                in: offscreenParent
            )
            defer { palette.dismiss(restoreParentFocus: false) }

            let frame = palette.panelFrame
            #expect(frame.minX >= visible.minX - 1)
            #expect(frame.minY >= visible.minY - 1)
            #expect(frame.maxX <= visible.maxX + 1)
            #expect(frame.maxY <= visible.maxY + 1)
        }
    }

    @Test("Only a palette closed by hand gives the focus back")
    @MainActor
    func focusAfterPalette() {
        let panel = QuickSwitcherPanel(theme: ThemeManager.fallbackOneDark)
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        defer { host.close() }

        var restoreCalls = 0
        panel.onDismiss = { restoreCalls += 1 }
        panel.present(snapshots: [], theme: ThemeManager.fallbackOneDark, in: host)
        #expect(panel.isVisible == true)

        // Simulating resignation to Settings/another app must NOT invoke terminal focus restore.
        panel.dismiss(restoreParentFocus: false)
        #expect(panel.isVisible == false)
        #expect(restoreCalls == 0)

        // Explicit Esc/close dismiss SHOULD restore focus.
        panel.present(snapshots: [], theme: ThemeManager.fallbackOneDark, in: host)
        panel.dismiss(restoreParentFocus: true)
        #expect(restoreCalls == 1)
    }
}

import Darwin
import Foundation
import Testing
@testable import MewtyCore

@Suite("TabStore")
@MainActor
struct TabStoreTests {
    @Test("Opening a folder starts one shell and keeps existing tabs and literal directory names")
    func openDirectoryInNewTab() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mew-\(UUID().uuidString) 喵缇 & 'test' ", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = TabStore { StubSession(profile: $0) }
        let profile = TabLaunchProfile.shell(workingDirectory: folder.path)
        store.launchProfiles([profile])
        let first = try #require(store.activeSession as? StubSession)
        #expect(store.sessions.count == 1)
        #expect(TerminalLaunchConfiguration.resolveInitialDirectory(first.workingDirectory) == folder.path)

        let parent = folder.deletingLastPathComponent().path
        store.launchProfiles([.shell(workingDirectory: parent)])
        #expect(store.sessions.count == 2)
        #expect(store.sessions.first?.id == first.id)
        #expect(first.terminateCallCount == 0)
        #expect(store.activeTabID == store.sessions.last?.id)
        #expect(store.activeSession?.workingDirectory == parent)
    }

    @Test("Creates tabs, activates newest, and inherits active tab CWD")
    func createsAndInheritsWorkingDirectory() {
        var createdProfiles: [TabLaunchProfile] = []
        let store = TabStore { profile in
            createdProfiles.append(profile)
            return StubSession(profile: profile)
        }

        let first = store.createTab(profile: .shell(workingDirectory: "/Users/dev/project-a")) as! StubSession
        first.resolvedWorkingDirectory = "/Users/dev/project-a/subdir"

        let second = store.createTab(profile: .agent(.claude)) as! StubSession

        #expect(store.sessions.count == 2)
        #expect(store.activeTabID == second.id)
        #expect(createdProfiles.count == 2)
        #expect(createdProfiles[1].workingDirectory == "/Users/dev/project-a/subdir")
        #expect(second.agentKind == .claude)
        #expect(second.status == .running)
    }

    @Test("Switches tabs by 1-based index and wraps with next/previous")
    func switchesTabsAndWraps() {
        let store = TabStore { StubSession(profile: $0) }
        let a = store.createTab(profile: .shell(workingDirectory: "/a"))
        let b = store.createTab(profile: .shell(workingDirectory: "/b"))
        let c = store.createTab(profile: .shell(workingDirectory: "/c"))

        store.selectTab(atOneBasedIndex: 1)
        #expect(store.activeTabID == a.id)

        store.selectPreviousTab()
        #expect(store.activeTabID == c.id)

        store.selectNextTab()
        #expect(store.activeTabID == a.id)

        store.selectTab(atOneBasedIndex: 2)
        #expect(store.activeTabID == b.id)

        // Out-of-bounds selection is a no-op.
        store.selectTab(atOneBasedIndex: 9)
        #expect(store.activeTabID == b.id)
    }

    @Test("Closes active tab, terminates session, selects neighbor, and notifies when empty")
    func closesTabsAndNotifiesWhenLastCloses() {
        var lastTabClosedCount = 0
        let store = TabStore { StubSession(profile: $0) }
        store.onLastTabClosed = { lastTabClosedCount += 1 }

        let a = store.createTab(profile: .shell(workingDirectory: "/a")) as! StubSession
        let b = store.createTab(profile: .shell(workingDirectory: "/b")) as! StubSession

        store.closeActiveTab()
        #expect(b.terminateCallCount == 1)
        #expect(store.sessions.count == 1)
        #expect(store.activeTabID == a.id)
        #expect(lastTabClosedCount == 0)

        // Spontaneous exit removes session without double-terminating.
        a.simulateSpontaneousExit()
        #expect(a.terminateCallCount == 0)
        #expect(store.sessions.isEmpty)
        #expect(store.activeTabID == nil)
        #expect(lastTabClosedCount == 1)
    }

    @Test("Toggles subagent tree expansion per tab")
    func togglesSubagentTree() {
        let store = TabStore { StubSession(profile: $0) }
        let tab = store.createTab()
        #expect(tab.isSubagentTreeExpanded == true)

        store.toggleSubagentTree(for: tab.id)
        #expect(tab.isSubagentTreeExpanded == false)
    }

    @Test("Cycles through waiting_input tabs with selectNextWaitingTab")
    func selectsNextWaitingTab() {
        let store = TabStore { StubSession(profile: $0) }
        let a = store.createTab(profile: .shell(workingDirectory: "/a")) as! StubSession
        let b = store.createTab(profile: .shell(workingDirectory: "/b")) as! StubSession
        let c = store.createTab(profile: .shell(workingDirectory: "/c")) as! StubSession

        a.status = .waitingInput
        b.status = .running
        c.status = .waitingInput

        store.selectTab(id: b.id)
        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == c.id)

        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == a.id)
    }

    @Test("Tracks prompt history, clears unread on selection, and routes quick jump")
    func tracksPromptsAttentionAndJump() {
        let store = TabStore { StubSession(profile: $0) }
        let a = store.createTab(profile: .agent(.claude, workingDirectory: "/a")) as! StubSession
        let b = store.createTab(profile: .shell(workingDirectory: "/b")) as! StubSession

        // Prompt and waiting alert arrive for background tab A via read-only transcript/telemetry.
        let entry = PromptHistoryEntry(text: "Inspect Otty docs", source: .transcript, agentKind: .claude)
        a.promptHistory.append(entry)
        a.status = .waitingInput
        a.hasUnreadNotification = true
        a.latestNotification = "Allow tool?"

        #expect(store.activeTabID == b.id)
        #expect(store.attentionCount == 1)
        #expect(store.attentionCount(excludingActiveTab: true) == 1)
        #expect(a.promptHistory.count == 1)
        let promptID = a.promptHistory[0].id

        // Jumping to prompt on background tab activates it, clears unread, and invokes jumpToPrompt
        let jumped = store.jumpToPrompt(tabID: a.id, promptID: promptID)
        #expect(jumped == true)
        #expect(store.activeTabID == a.id)
        #expect(a.hasUnreadNotification == false)
        #expect(a.jumpedPromptIDs == [promptID])
        // Foreground active waiting tab is excluded from Dock attention badge while viewed.
        #expect(store.attentionCount(excludingActiveTab: true) == 0)
    }

    @Test("Evaluates per-tab close confirmation rules honoring ignoreIdleAgents")
    func evaluatesPerTabCloseConfirmation() {
        let store = TabStore { StubSession(profile: $0) }
        let shellTab = store.createTab(profile: .shell(workingDirectory: "/a")) as! StubSession
        let agentTab = store.createTab(profile: .agent(.claude, workingDirectory: "/b")) as! StubSession

        // Idle shell never prompts
        shellTab.status = .idle
        #expect(store.shouldConfirmClosing(session: shellTab, ignoreIdleAgents: true) == false)
        #expect(store.shouldConfirmClosing(session: shellTab, ignoreIdleAgents: false) == false)

        // Running agent always prompts
        agentTab.status = .running
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: true) == true)
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: false) == true)

        // Waiting-for-input agent always prompts regardless of ignoreIdleAgents
        agentTab.status = .waitingInput
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: true) == true)
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: false) == true)

        // Idle agent with an active subagent always prompts regardless of ignoreIdleAgents
        agentTab.status = .idle
        agentTab.subagents = [SubagentNode(id: "sub-1", name: "Explore", state: .running)]
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: true) == true)
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: false) == true)

        // Idle agent with only finished subagents prompts only when ignoreIdleAgents is false
        agentTab.subagents = [SubagentNode(id: "sub-1", name: "Explore", state: .done)]
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: true) == false)
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: false) == true)
        #expect(store.sessionsRequiringCloseConfirmation(ignoreIdleAgents: true).isEmpty)
        #expect(!store.sessionsRequiringCloseConfirmation(ignoreIdleAgents: false).isEmpty)

        // Already-exited agent never prompts
        agentTab.hasExited = true
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: false) == false)
        agentTab.hasExited = false

        // Safe defaults & v1 -> v2 migration for close confirmation
        let defaults = MewtySettingsValues()
        #expect(defaults.confirmBeforeClosingActiveTabs == true)
        #expect(defaults.ignoreIdleAgentsOnClose == false)

        // Syncs isTabSelected cleanly across tabs
        #expect(agentTab.isTabSelected == true)
        #expect(shellTab.isTabSelected == false)
        store.selectTab(id: shellTab.id)
        #expect(shellTab.isTabSelected == true)
        #expect(agentTab.isTabSelected == false)
    }

    @Test("MewtySettings migrates legacy v1 close defaults to safe v2 defaults while preserving explicit v2 opt-out")
    func migratesLegacyCloseDefaultsSafely() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-close-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Legacy v1 settings file with old defaults -> migrates once to safe v2 defaults
        let v1URL = tempDir.appendingPathComponent("v1.json")
        let v1JSON = #"{"confirmBeforeClosingActiveTabs":false,"ignoreIdleAgentsOnClose":true}"#
        try v1JSON.write(to: v1URL, atomically: true, encoding: .utf8)

        let migrated = MewtySettings(configFileURL: v1URL)
        #expect(migrated.values.settingsSchemaVersion == MewtySettingsValues.currentSchemaVersion)
        #expect(migrated.values.confirmBeforeClosingActiveTabs == true)
        #expect(migrated.values.ignoreIdleAgentsOnClose == false)

        // 2. Explicit user opt-out on v2 stays false across reload
        migrated.update {
            $0.confirmBeforeClosingActiveTabs = false
            $0.ignoreIdleAgentsOnClose = true
        }
        let reloaded = MewtySettings(configFileURL: v1URL)
        #expect(reloaded.values.confirmBeforeClosingActiveTabs == false)
        #expect(reloaded.values.ignoreIdleAgentsOnClose == true)

        // 3. Close confirmation messages reflect agent status and multi-tab count clearly.
        let store = TabStore { StubSession(profile: $0) }
        let claude = store.createTab(profile: .agent(.claude, workingDirectory: "/repo-a")) as! StubSession
        claude.status = .waitingInput
        #expect(CloseConfirmation.message(for: [claude]).contains("waiting for your input"))

        let pi = store.createTab(profile: .agent(.pi, workingDirectory: "/repo-b")) as! StubSession
        let multiMsg = CloseConfirmation.message(for: [claude, pi])
        #expect(multiMsg.contains("2 tabs"))
        #expect(multiMsg.contains("repo-a · claude"))
        #expect(multiMsg.contains("repo-b · pi"))
    }

    @Test("A running subagent keeps the Mac awake")
    func subagentPreventsSleep() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let tab = StubSession(profile: .agent(.claude, workingDirectory: "/tmp/repo"))
        tab.trackedAgentPID = 777_001
        let store = TabStore(settings: settings) { _ in tab }
        _ = store.createTab()

        tab.status = .idle
        tab.subagents = [SubagentNode(id: "s1", name: "Worker", state: .running)]
        store.syncSleepPrevention()
        #expect(store.isPreventingSleep == true)

        tab.subagents = [SubagentNode(id: "s1", name: "Worker", state: .done)]
        store.syncSleepPrevention()
        #expect(store.isPreventingSleep == false)
    }

    @Test("The tabs of a recipe open in one change")
    func recipeOpensAtOnce() {
        let store = TabStore { StubSession(profile: $0) }
        var structuralCount = 0
        store.onScopedChange = { scope in
            if scope == .structural { structuralCount += 1 }
        }
        let multiRecipe = MewtyRecipe(
            name: "Multi",
            tabs: [
                RecipeTabItem(workingDirectory: "/tmp", agentKind: .claude),
                RecipeTabItem(workingDirectory: "/tmp", agentKind: .shell),
                RecipeTabItem(workingDirectory: "/tmp", agentKind: .pi),
            ]
        )
        store.launchRecipe(multiRecipe)
        #expect(structuralCount == 1)
        #expect(store.sessions.count == 3)
    }

    @Test("Clicking a subagent selects its tab and jumps to it")
    func clickOnSubagent() {
        let stubA = StubSession(profile: .agent(.claude))
        let stubB = StubSession(profile: .agent(.claude))
        for stub in [stubA, stubB] {
            stub.subagents = [
                SubagentNode(id: "sub-42", name: "Explore", task: "Audit GhosttyRuntime lifecycle", state: .running),
            ]
        }
        var queue = [stubA, stubB]
        let store = TabStore { _ in queue.removeFirst() }
        _ = store.createTab(profile: .agent(.claude))
        _ = store.createTab(profile: .agent(.claude))
        #expect(store.activeTabID == stubB.id)

        // Clicking sub-42 under stubA switches to stubA, highlights sub-42, and invokes jumpToSubagent.
        let ok = store.jumpToSubagent(tabID: stubA.id, subagentID: "sub-42")
        #expect(ok == true)
        #expect(store.activeTabID == stubA.id)
        #expect(store.selectedSubagentID == "sub-42")
        #expect(store.snapshots.first(where: { $0.id == stubA.id })?.selectedSubagentID == "sub-42")
        #expect(stubA.jumpedSubagentIDs == ["sub-42"])

        // Selecting main tab clears subagent selection highlight.
        store.selectTab(id: stubA.id)
        #expect(store.selectedSubagentID == nil)
    }
}

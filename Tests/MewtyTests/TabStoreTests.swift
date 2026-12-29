import Darwin
import Foundation
import Testing
@testable import MewtyCore

@MainActor
private final class FakeTabSession: TabSessionProviding {
    let id: UUID
    var workingDirectory: String
    var resolvedWorkingDirectory: String
    var projectName: String
    var gitBranch: String?
    var agentKind: AgentKind
    var status: AgentStatus
    var displayTitle: String
    var ttyName: String?
    var foregroundPID: pid_t?
    var trackedAgentPID: pid_t?
    var sessionID: String?
    var transcriptPath: String?
    var promptHistory: [PromptHistoryEntry] = []
    var latestNotification: String?
    var hasUnreadNotification: Bool = false
    var isTabSelected: Bool = false
    var subagents: [SubagentNode] = []
    var isSubagentTreeExpanded: Bool = true
    var hasExited: Bool = false
    var terminateCallCount: Int = 0
    var appliedEvents: [HookEvent] = []
    var jumpedPromptIDs: [String] = []

    var onChange: ((any TabSessionProviding) -> Void)?
    var onExited: ((any TabSessionProviding) -> Void)?

    init(profile: TabLaunchProfile) {
        self.id = UUID()
        let dir = profile.workingDirectory ?? "/tmp/default"
        self.workingDirectory = dir
        self.resolvedWorkingDirectory = dir
        self.projectName = (dir as NSString).lastPathComponent
        self.agentKind = profile.agentKind
        self.status = profile.agentKind == .shell ? .idle : .running
        self.displayTitle = profile.titleOverride ?? (dir as NSString).lastPathComponent
    }

    func applyHookEvent(_ event: HookEvent) {
        appliedEvents.append(event)
        if let agent = event.agent, agent != .shell {
            agentKind = agent
        }
        if let sid = event.sessionID {
            sessionID = sid
        }
        if let path = event.transcriptPath {
            transcriptPath = path
        }
        if let prompt = event.prompt {
            promptHistory.append(PromptHistoryEntry(text: prompt, source: .hook, agentKind: agentKind))
        }
        switch event.event {
        case .running:
            status = .running
        case .waitingInput:
            status = .waitingInput
            hasUnreadNotification = true
            latestNotification = event.notificationMessage ?? "Waiting for input"
        case .idle, .sessionEnd:
            status = .idle
        case .subagentStart:
            if let sub = event.subagent {
                subagents.append(SubagentNode(id: sub.id, name: sub.name ?? sub.id, task: sub.task, status: .running))
            }
            if status == .idle { status = .running }
        case .subagentStop:
            if let sub = event.subagent, let idx = subagents.firstIndex(where: { $0.id == sub.id }) {
                subagents[idx].status = .idle
            }
        }
        onChange?(self)
    }

    func markNotificationsRead() {
        hasUnreadNotification = false
    }

    func jumpToPrompt(id: String) -> Bool {
        jumpedPromptIDs.append(id)
        return promptHistory.contains { $0.id == id }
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

@Suite("TabStore")
@MainActor
struct TabStoreTests {
    @Test("Creates tabs, activates newest, and inherits active tab CWD")
    func createsAndInheritsWorkingDirectory() {
        var createdProfiles: [TabLaunchProfile] = []
        let store = TabStore { profile in
            createdProfiles.append(profile)
            return FakeTabSession(profile: profile)
        }

        let first = store.createTab(profile: .shell(workingDirectory: "/Users/dev/project-a")) as! FakeTabSession
        first.resolvedWorkingDirectory = "/Users/dev/project-a/subdir"

        let second = store.createTab(profile: .agent(.claude)) as! FakeTabSession

        #expect(store.sessions.count == 2)
        #expect(store.activeTabID == second.id)
        #expect(createdProfiles.count == 2)
        #expect(createdProfiles[1].workingDirectory == "/Users/dev/project-a/subdir")
        #expect(second.agentKind == .claude)
        #expect(second.status == .running)
    }

    @Test("Switches tabs by 1-based index and wraps with next/previous")
    func switchesTabsAndWraps() {
        let store = TabStore { FakeTabSession(profile: $0) }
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
        let store = TabStore { FakeTabSession(profile: $0) }
        store.onLastTabClosed = { lastTabClosedCount += 1 }

        let a = store.createTab(profile: .shell(workingDirectory: "/a")) as! FakeTabSession
        let b = store.createTab(profile: .shell(workingDirectory: "/b")) as! FakeTabSession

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
        let store = TabStore { FakeTabSession(profile: $0) }
        let tab = store.createTab()
        #expect(tab.isSubagentTreeExpanded == true)

        store.toggleSubagentTree(for: tab.id)
        #expect(tab.isSubagentTreeExpanded == false)
    }

    @Test("Routes Hook events by tab_id, PID fallback, and CWD fallback")
    func routesHookEventsAcrossFallbackTiers() {
        let store = TabStore { FakeTabSession(profile: $0) }
        let tabA = store.createTab(profile: .shell(workingDirectory: "/Users/dev/alpha")) as! FakeTabSession
        let tabB = store.createTab(profile: .agent(.claude, workingDirectory: "/Users/dev/beta")) as! FakeTabSession
        tabA.trackedAgentPID = 7001

        // 1. Exact tab_id match
        let exact = HookEvent(tabID: tabA.id, agent: .pi, event: .waitingInput, sessionID: "s1")
        let exactMatched = store.handleHookEvent(exact)
        #expect(exactMatched == tabA.id)
        #expect(tabA.status == .waitingInput)
        #expect(tabA.agentKind == .pi)
        #expect(tabA.sessionID == "s1")

        // 2. PID fallback when tab_id is omitted
        let byPID = HookEvent(tabID: nil, agent: .pi, event: .idle, pid: 7001)
        let pidMatched = store.handleHookEvent(byPID)
        #expect(pidMatched == tabA.id)
        #expect(tabA.status == .idle)

        // 3. CWD fallback when both tab_id and matching PID are absent
        let byCWD = HookEvent(tabID: nil, agent: .claude, event: .waitingInput, cwd: "/Users/dev/beta/")
        let cwdMatched = store.handleHookEvent(byCWD)
        #expect(cwdMatched == tabB.id)
        #expect(tabB.status == .waitingInput)
    }

    @Test("Cycles through waiting_input tabs with selectNextWaitingTab")
    func selectsNextWaitingTab() {
        let store = TabStore { FakeTabSession(profile: $0) }
        let a = store.createTab(profile: .shell(workingDirectory: "/a")) as! FakeTabSession
        let b = store.createTab(profile: .shell(workingDirectory: "/b")) as! FakeTabSession
        let c = store.createTab(profile: .shell(workingDirectory: "/c")) as! FakeTabSession

        a.status = .waitingInput
        b.status = .running
        c.status = .waitingInput

        store.selectTab(id: b.id)
        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == c.id)

        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == a.id)
    }

    @Test("Tracks prompt history via Hook, clears unread on selection, and routes quick jump")
    func tracksPromptsAttentionAndJump() {
        let store = TabStore { FakeTabSession(profile: $0) }
        let a = store.createTab(profile: .agent(.claude, workingDirectory: "/a")) as! FakeTabSession
        let b = store.createTab(profile: .shell(workingDirectory: "/b")) as! FakeTabSession

        // Prompt arrives for background tab A
        store.handleHookEvent(HookEvent(tabID: a.id, agent: .claude, event: .running, prompt: "Inspect Otty docs"))
        store.handleHookEvent(HookEvent(tabID: a.id, agent: .claude, event: .waitingInput, notificationMessage: "Allow tool?"))

        #expect(store.activeTabID == b.id)
        #expect(store.attentionCount == 1)
        #expect(a.promptHistory.count == 1)
        let promptID = a.promptHistory[0].id

        // Jumping to prompt on background tab activates it, clears unread, and invokes jumpToPrompt
        let jumped = store.jumpToPrompt(tabID: a.id, promptID: promptID)
        #expect(jumped == true)
        #expect(store.activeTabID == a.id)
        #expect(a.hasUnreadNotification == false)
        #expect(a.jumpedPromptIDs == [promptID])
    }

    @Test("Evaluates per-tab close confirmation rules honoring ignoreIdleAgents")
    func evaluatesPerTabCloseConfirmation() {
        let store = TabStore { FakeTabSession(profile: $0) }
        let shellTab = store.createTab(profile: .shell(workingDirectory: "/a")) as! FakeTabSession
        let agentTab = store.createTab(profile: .agent(.claude, workingDirectory: "/b")) as! FakeTabSession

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
        agentTab.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: true) == true)
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: false) == true)

        // Idle agent with only finished subagents prompts only when ignoreIdleAgents is false
        agentTab.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .idle, isFinished: true)]
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: true) == false)
        #expect(store.shouldConfirmClosing(session: agentTab, ignoreIdleAgents: false) == true)
        #expect(store.hasActiveRunningSessions(ignoreIdleAgents: true) == false)
        #expect(store.hasActiveRunningSessions(ignoreIdleAgents: false) == true)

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
        let store = TabStore { FakeTabSession(profile: $0) }
        let claude = store.createTab(profile: .agent(.claude, workingDirectory: "/repo-a")) as! FakeTabSession
        claude.displayTitle = "repo-a · claude"
        claude.status = .waitingInput
        #expect(MainWindowController.closeConfirmationMessage(for: [claude]).contains("waiting for your input"))

        let codex = store.createTab(profile: .agent(.codex, workingDirectory: "/repo-b")) as! FakeTabSession
        codex.displayTitle = "repo-b · codex"
        let multiMsg = MainWindowController.closeConfirmationMessage(for: [claude, codex])
        #expect(multiMsg.contains("2 tabs"))
        #expect(multiMsg.contains("repo-a · claude"))
        #expect(multiMsg.contains("repo-b · codex"))
    }
}

import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import MewtyCore

@Suite("Agent Status Telemetry Simulation & Settings Gap Fixes")
struct AgentStatusSimulationTests {
    // MARK: - Pure Telemetry Classification Tests

    @Test("Classifies OSC 9;4 progress reports into running, waitingInput, and idle")
    func classifiesOSC94ProgressStates() {
        #expect(AgentStatusTelemetry.status(forProgressState: .indeterminate) == .running)
        #expect(AgentStatusTelemetry.status(forProgressState: .set) == .running)
        #expect(AgentStatusTelemetry.status(forProgressState: .pause) == .waitingInput)
        #expect(AgentStatusTelemetry.status(forProgressState: .error) == .waitingInput)
        #expect(AgentStatusTelemetry.status(forProgressState: .remove) == .idle)
    }

    @Test("Classifies OSC 0/2 spinner, ready, and attention titles accurately")
    func classifiesTitleTelemetryTransitions() {
        // Braille spinner -> running
        let spin1 = AgentStatusTelemetry.classifyTitle("⠋ Claude Code", previouslyHadSpinner: false)
        #expect(spin1.status == .running)
        #expect(spin1.hasActiveSpinner == true)

        // Ready marker `✳` -> idle
        let ready = AgentStatusTelemetry.classifyTitle("✳ Claude Code", previouslyHadSpinner: true)
        #expect(ready.status == .idle)
        #expect(ready.hasActiveSpinner == false)

        // Transitioning from spinner to plain static title -> idle
        let settled = AgentStatusTelemetry.classifyTitle("Claude Code", previouslyHadSpinner: true)
        #expect(settled.status == .idle)
        #expect(settled.hasActiveSpinner == false)

        // Static title without prior spinner does not falsely alter status
        let staticTitle = AgentStatusTelemetry.classifyTitle("pi - Mewty", previouslyHadSpinner: false)
        #expect(staticTitle.status == nil)
        #expect(staticTitle.hasActiveSpinner == false)

        // Attention title -> waitingInput
        let attention = AgentStatusTelemetry.classifyTitle("🔔 Permission required", previouslyHadSpinner: true)
        #expect(attention.status == .waitingInput)
        #expect(attention.hasActiveSpinner == false)

        // Ready marker `✳` takes priority over prose mentioning "waiting for input".
        let readyWithWaitingProse = AgentStatusTelemetry.classifyTitle("✳ Fix waiting for input", previouslyHadSpinner: false)
        #expect(readyWithWaitingProse.status == .idle)
    }

    @Test("Classifies OSC 9/777 desktop notifications into waitingInput vs idle")
    func classifiesDesktopNotifications() {
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Approve Bash command?") == .waitingInput)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Agy", body: "Needs input to continue") == .waitingInput)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Cannot proceed without approval") == .waitingInput)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Codex", body: "Turn complete") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Pi", body: "Task finished") == .idle)
    }

    @Test("Classifies agent screen tails across working, waitingInput, and idle prompts without false positives")
    func classifiesAgentScreenTails() {
        let permissionScreen = """
        Bash(rm -rf build)
        Do you want to proceed?
        ❯ 1. Yes
          2. Yes, and don't ask again
          3. No (Esc to cancel)
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(permissionScreen, agentKind: .claude) == .waitingInput)

        // "Press Esc to cancel" while actively working must resolve to `.running`, NOT `.waitingInput`!
        let workingCancelFooter = """
        Streaming response...
        Press Esc to cancel
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(workingCancelFooter, agentKind: .agy) == .running)

        // Static status bar leading with `·` + ellipsis must NOT lock an idle prompt into `.running`!
        let idleStatusBarWithDot = """
        · ~/Developer/sandbox/mewty…
        ❯ 
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(idleStatusBarWithDot, agentKind: .claude) == .idle)

        let workingScreen = """
        Reading Sources/MewtyCore/Tabs/TerminalSession.swift
        ✻ Analyzing tab state machine… (4s · ↑ 1.2k tokens)
        ─────────────────────────────────────────────
        esc to interrupt
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(workingScreen, agentKind: .claude) == .running)

        let agyWorkingScreen = """
        ⠋ Searching codebase...
        Press Esc to stop
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(agyWorkingScreen, agentKind: .agy) == .running)

        let idleScreen = """
        Done! All 41 tests passed.
        ─────────────────────────────────────────────
        ❯ 
        ? for shortcuts
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(idleScreen, agentKind: .claude) == .idle)

        let agyIdleScreen = """
        Updated TabRowView.swift and TerminalSession.swift.
        › 
        Type a message...
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(agyIdleScreen, agentKind: .agy) == .idle)

        // Plain shell tabs are ignored by agent screen classifier
        #expect(AgentStatusTelemetry.classifyScreenTail(idleScreen, agentKind: .shell) == nil)
    }

    // MARK: - Simulated TerminalSession Lifecycle (Zero Real Hooks Modified)

    @Test("Simulates full zero-hook agent lifecycles on TerminalSession via OSC 9;4, titles, notifications, and screen tails")
    @MainActor
    func simulatesZeroHookAgentLifecycles() {
        let session = TerminalSession(profile: TabLaunchProfile(agentKind: .pi, command: "/bin/cat"))
        defer { session.terminate() }

        // 1. Fresh agent session starts idle (NOT permanently stuck on green `.running`!)
        #expect(session.agentKind == .pi)
        #expect(session.status == .idle)

        // 2. Simulate Pi / Claude OSC 9;4 indeterminate -> running -> pause -> waitingInput -> remove -> idle
        session.terminalDidReportProgress(state: .indeterminate, percent: nil)
        #expect(session.status == .running)
        #expect(session.hasUnreadNotification == false)

        session.terminalDidReportProgress(state: .pause, percent: nil)
        #expect(session.status == .waitingInput)
        #expect(session.hasUnreadNotification == true)

        session.terminalDidReportProgress(state: .indeterminate, percent: nil)
        #expect(session.status == .running)
        #expect(session.hasUnreadNotification == false)
        #expect(session.latestNotification == nil)

        session.terminalDidReportProgress(state: .remove, percent: nil)
        #expect(session.status == .idle)

        // 3. Simulate Claude title spinner + desktop notification on a separate session without OSC 9;4
        let claudeSession = TerminalSession(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"))
        defer { claudeSession.terminate() }
        #expect(claudeSession.status == .idle)

        claudeSession.terminalDidChangeTitle("⠋ Fixing tab status")
        #expect(claudeSession.status == .running)

        claudeSession.terminalDidRequestDesktopNotification(title: "Claude Code", body: "Permission required to run tests")
        #expect(claudeSession.status == .waitingInput)
        #expect(claudeSession.hasUnreadNotification == true)
        #expect(claudeSession.latestNotification?.contains("Permission required") == true)

        claudeSession.terminalDidChangeTitle("⠙ Running swift test")
        #expect(claudeSession.status == .running)
        #expect(claudeSession.hasUnreadNotification == false)

        claudeSession.terminalDidChangeTitle("✳ Fixing tab status")
        #expect(claudeSession.status == .idle)

        // 4. Simulate Agy screen-tail fallback without OSC 9;4 or hooks
        let agySession = TerminalSession(profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"))
        defer { agySession.terminate() }
        #expect(agySession.status == .idle)

        #expect(agySession.applySimulatedScreenTail("⠋ Thinking...\nctrl+c to interrupt") == true)
        #expect(agySession.status == .running)

        #expect(agySession.applySimulatedScreenTail("Approve command?\n❯ 1. Yes\n  2. No") == true)
        #expect(agySession.status == .waitingInput)

        #expect(agySession.applySimulatedScreenTail("Finished!\n› \nType a message...") == true)
        #expect(agySession.status == .idle)
    }

    @Test("OSC 9;4 running state clears stale unread notification from previous attention alert")
    @MainActor
    func runningClearsStaleUnreadNotification() {
        let session = TerminalSession(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"))
        defer { session.terminate() }

        session.terminalDidRequestDesktopNotification(title: "Claude", body: "Approve edit?")
        #expect(session.status == .waitingInput)
        #expect(session.hasUnreadNotification == true)

        session.terminalDidReportProgress(state: .indeterminate, percent: nil)
        #expect(session.status == .running)
        #expect(session.hasUnreadNotification == false)
        #expect(session.latestNotification == nil)

        session.terminalDidReportProgress(state: .remove, percent: nil)
        #expect(session.status == .idle)
    }

    // MARK: - Audited Settings Gap Verification

    @Test("TerminalStageView maintains solid backing and StageHeaderView preserves whole-word agent tags")
    @MainActor
    func solidStageBackingAndWholeWordHeaderAgentTag() {
        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let solidTheme = ThemeManager.fallbackOneDark

        stage.applyTheme(solidTheme)
        #expect(stage.layer?.backgroundColor?.alpha == 1.0)

        // Project named `"api"` running `.pi` must NOT suppress `"· pi"` via naive substring match!
        let apiPiSnapshot = TabSnapshot(
            id: UUID(),
            displayTitle: "api",
            projectName: "api",
            workingDirectory: "/tmp/api",
            agentKind: .pi,
            status: .running,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        stage.updateHeader(snapshot: apiPiSnapshot)
        #expect(stage.headerView.currentTitleText == "api")
        #expect(stage.headerView.currentAgentSuffixForTesting == "· pi")
    }

    @Test("Agent OSC titles sanitize spinner/ready prefixes and sync into both left tab and right stage header")
    @MainActor
    func agentTitlesSyncToLeftTabAndRightStageHeader() {
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("⠋ Fix sidebar layout", agentKind: .claude) == "Fix sidebar layout")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("✳ Fix sidebar layout", agentKind: .claude) == "Fix sidebar layout")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("π - Refactor auth - Mewty", agentKind: .pi) == "Refactor auth - Mewty")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("✳ Claude Code", agentKind: .claude) == nil)
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("agy", agentKind: .agy) == nil)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-title-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let isolatedSettings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        isolatedSettings.update { $0.allowProgramsToSetTitle = false }

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"),
            settings: isolatedSettings
        )
        defer { session.terminate() }

        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 720, height: 480))

        // Generic startup title falls back to `projectName · agent`
        session.terminalDidChangeTitle("✳ Claude Code")
        #expect(session.displayTitle == "\(session.projectName) · claude")

        // Real agent task title updates displayTitle (used by left TabRowView AND right StageHeaderView)
        session.terminalDidChangeTitle("⠋ Align traffic lights")
        #expect(session.status == .running)
        #expect(session.displayTitle == "Align traffic lights")

        let snapshot = TabSnapshot(
            id: session.id,
            displayTitle: session.displayTitle,
            projectName: session.projectName,
            workingDirectory: session.workingDirectory,
            agentKind: session.agentKind,
            status: session.status,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        stage.updateHeader(snapshot: snapshot)
        #expect(stage.headerView.currentTitleText == "Align traffic lights")

        // Ready marker keeps clean title while transitioning to idle
        session.terminalDidChangeTitle("✳ Align traffic lights")
        #expect(session.status == .idle)
        #expect(session.displayTitle == "Align traffic lights")
    }

    @Test("MainWindowController aligns +, Notifications, Left Rail, Stage Title, and Right Details Panel to Apple official traffic lights")
    @MainActor
    func mainWindowHeaderControlsAlignWithAppleTrafficLights() throws {
        final class StubSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory = "/tmp/Mewty"
            var resolvedWorkingDirectory = "/tmp/Mewty"
            var projectName = "Mewty"
            var gitBranch: String? = "main"
            var agentKind: AgentKind = .claude
            var status: AgentStatus = .running
            var displayTitle = "Align traffic lights"
            var ttyName: String?
            var foregroundPID: pid_t?
            var trackedAgentPID: pid_t?
            var sessionID: String?
            var transcriptPath: String?
            var promptHistory: [PromptHistoryEntry] = []
            var latestNotification: String?
            var hasUnreadNotification = false
            var isTabSelected = true
            var subagents: [SubagentNode] = []
            var isSubagentTreeExpanded = true
            var hasExited = false
            var onChange: ((any TabSessionProviding) -> Void)?
            var onExited: ((any TabSessionProviding) -> Void)?
            func markNotificationsRead() {}
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let store = TabStore { _ in StubSession() }
        let controller = MainWindowController(tabStore: store)
        defer { controller.close() }

        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        #expect(window.toolbarStyle == .unifiedCompact)
        #expect(window.titlebarSeparatorStyle == .none)

        // Open right Details Panel so all 3 columns can be measured simultaneously
        controller.toggleDetailsPanel(nil)
        controller.syncWindowChromeMetrics()
        window.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let closeBtn = try #require(window.standardWindowButton(.closeButton))
        let zoomBtn = try #require(window.standardWindowButton(.zoomButton))
        let closeRect = closeBtn.convert(closeBtn.bounds, to: contentView)
        let zoomRect = zoomBtn.convert(zoomBtn.bounds, to: contentView)

        let leftControls = controller.railView.headerControlsViewForTesting
        let leftRect = leftControls.convert(leftControls.bounds, to: contentView)
        #expect(abs(leftRect.midY - closeRect.midY) < 0.5)
        #expect(leftRect.minX > zoomRect.maxX)

        let stageTitle = controller.stageView.headerView.titleContainerForTesting
        let titleRect = stageTitle.convert(stageTitle.bounds, to: contentView)
        #expect(abs(titleRect.midY - closeRect.midY) < 0.5)
        #expect(controller.stageView.headerView.currentTitleText == "Align traffic lights")

        let detailsHide = controller.detailsPanelView.headerHideButtonForTesting
        let detailsHideRect = detailsHide.convert(detailsHide.bounds, to: contentView)
        #expect(abs(detailsHideRect.midY - closeRect.midY) < 0.5)

        // Collapse left rail & close right panel -> verify stage left/right toggle buttons align too!
        controller.toggleSidebar(nil)
        controller.toggleDetailsPanel(nil)
        window.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let stageLeftBtn = controller.stageView.headerView.leftSidebarButtonForTesting
        let stageLeftRect = stageLeftBtn.convert(stageLeftBtn.bounds, to: contentView)
        #expect(abs(stageLeftRect.midY - closeRect.midY) < 0.5)
        #expect(stageLeftRect.minX >= zoomRect.maxX + 8)

        let stageRightBtn = controller.stageView.headerView.rightSidebarButtonForTesting
        let stageRightRect = stageRightBtn.convert(stageRightBtn.bounds, to: contentView)
        #expect(abs(stageRightRect.midY - closeRect.midY) < 0.5)
    }

    @Test("TabRowView renders Glow Dot, Minimal Dot, and Accent Bar across active and background agent states")
    @MainActor
    func tabRowViewRendersAllIndicatorStyles() {
        let theme = ThemeManager.fallbackOneDark
        let tabID = UUID()
        let row = TabRowView(tabID: tabID, theme: theme, onRailAction: { _ in })

        let bgRunning = TabSnapshot(
            id: tabID,
            displayTitle: "Mewty · agy",
            projectName: "Mewty",
            workingDirectory: "/tmp/Mewty",
            agentKind: .agy,
            status: .running,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: false
        )

        let indicatorBar = row.indicatorBarView
        let dotView = row.statusDotView

        // 1. Accent Bar shows left bar even on inactive running tab
        let accentPrefs = ChromeDisplayPreferences(statusIndicatorStyle: .accentBar)
        row.configure(snapshot: bgRunning, index: 1, isInboxMode: false, displayPreferences: accentPrefs)
        #expect(indicatorBar.isHidden == false)
        #expect(dotView.layer?.shadowOpacity == 0)

        // 2. Glow Dot hides left bar (on non-bar themes) and glows the running dot
        let glowPrefs = ChromeDisplayPreferences(statusIndicatorStyle: .glowDot)
        row.configure(snapshot: bgRunning, index: 1, isInboxMode: false, displayPreferences: glowPrefs)
        #expect(indicatorBar.isHidden == true)
        #expect((dotView.layer?.shadowOpacity ?? 0) > 0.4)

        // 3. Minimal Dot disables glow
        let minimalPrefs = ChromeDisplayPreferences(statusIndicatorStyle: .minimalDot)
        row.configure(snapshot: bgRunning, index: 1, isInboxMode: false, displayPreferences: minimalPrefs)
        #expect(indicatorBar.isHidden == true)
        #expect(dotView.layer?.shadowOpacity == 0)
    }

    @Test("MewtySettings.ensureConfigFileExists writes file on fresh path")
    @MainActor
    func ensureConfigFileExistsCreatesFile() {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-settings-\(UUID().uuidString)/settings.json")
        defer { try? FileManager.default.removeItem(at: tempFile.deletingLastPathComponent()) }

        let store = MewtySettings(configFileURL: tempFile)
        #expect(FileManager.default.fileExists(atPath: tempFile.path) == false)

        store.ensureConfigFileExists()
        #expect(FileManager.default.fileExists(atPath: tempFile.path) == true)
    }

    @Test("ThemeSwatchGridView preserves filter mode and search query across restore")
    @MainActor
    func themeSwatchGridPreservesFilterState() {
        let grid = ThemeSwatchGridView(themeManager: .shared)
        grid.restoreFilterState(modeIndex: 2, query: "nord")
        let state = grid.filterState
        #expect(state.modeIndex == 2)
        #expect(state.query == "nord")
    }

    @Test("sanitizedAgentTitle strips agent prefixes and TabRowView keeps working directory on line 1 with agent title on line 2")
    @MainActor
    func twoLineTabRowKeepsWorkingDirectoryAndShowsAgentTitle() {
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("agy · Modify tab layout", agentKind: .agy) == "Modify tab layout")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("Antigravity - Fix Inbox", agentKind: .agy) == "Fix Inbox")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("✦ 优化左侧tab标题", agentKind: .agy) == "优化左侧tab标题")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("Claude Code - Audit hooks", agentKind: .claude) == "Audit hooks")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("Codex - Run tests", agentKind: .codex) == "Run tests")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("Antigravity CLI", agentKind: .agy) == nil)

        let theme = ThemeManager.fallbackOneDark
        let prefs = ChromeDisplayPreferences.default
        let tabID = UUID()
        let row = TabRowView(tabID: tabID, theme: theme, displayPreferences: prefs, onRailAction: { _ in })

        // 1. Agent without agentTitle -> single line (28pt) showing working directory format `Mewty · agy`
        let noTitleSnap = TabSnapshot(
            id: tabID,
            displayTitle: "Mewty · agy",
            agentTitle: nil,
            projectName: "Mewty",
            workingDirectory: "/Users/dev/Mewty",
            agentKind: .agy,
            status: .running,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        let grew0 = row.configure(snapshot: noTitleSnap, index: 1, isInboxMode: false, displayPreferences: prefs)
        #expect(grew0 == false)
        #expect(row.titleTextField.stringValue == "Mewty · agy")
        #expect(row.subtitleTextField.isHidden == true)

        // 2. Agent emits title -> expands to 2 lines: line 1 stays `Mewty · agy`, line 2 shows agentTitle!
        let withTitleSnap = TabSnapshot(
            id: tabID,
            displayTitle: "Modify tab layout and fix inbox",
            agentTitle: "Modify tab layout and fix inbox",
            projectName: "Mewty",
            workingDirectory: "/Users/dev/Mewty",
            agentKind: .agy,
            status: .idle,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        let grew1 = row.configure(snapshot: withTitleSnap, index: 1, isInboxMode: false, displayPreferences: prefs)
        #expect(grew1 == true)
        #expect(row.titleTextField.stringValue == "Mewty · agy")
        #expect(row.subtitleTextField.isHidden == false)
        #expect(row.subtitleTextField.stringValue == "Modify tab layout and fix inbox")

        // 3. Redundant agentTitle matching projectName (e.g. Pi default `π - Mewty`) collapses cleanly to 1 line
        let redundantSnap = TabSnapshot(
            id: tabID,
            displayTitle: "Mewty",
            agentTitle: "Mewty",
            projectName: "Mewty",
            workingDirectory: "/Users/dev/Mewty",
            agentKind: .pi,
            status: .idle,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        let shrank = row.configure(snapshot: redundantSnap, index: 1, isInboxMode: false, displayPreferences: prefs)
        #expect(shrank == true)
        #expect(row.titleTextField.stringValue == "Mewty · pi")
        #expect(row.subtitleTextField.isHidden == true)

        // 4. Custom rename on line 1 preserves distinct agentTitle on line 2; matching customTitle hides duplicate
        let renamedSnap = TabSnapshot(
            id: tabID,
            displayTitle: "UI Sprint",
            customTitle: "UI Sprint",
            agentTitle: "Modify tab layout and fix inbox",
            projectName: "Mewty",
            workingDirectory: "/Users/dev/Mewty",
            agentKind: .agy,
            status: .idle,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        row.configure(snapshot: renamedSnap, index: 1, isInboxMode: false, displayPreferences: prefs)
        #expect(row.titleTextField.stringValue == "UI Sprint")
        #expect(row.subtitleTextField.isHidden == false)
        #expect(row.subtitleTextField.stringValue == "Modify tab layout and fix inbox")

        let matchingRenameSnap = TabSnapshot(
            id: tabID,
            displayTitle: "Modify tab layout and fix inbox",
            customTitle: "Modify tab layout and fix inbox",
            agentTitle: "Modify tab layout and fix inbox",
            projectName: "Mewty",
            workingDirectory: "/Users/dev/Mewty",
            agentKind: .agy,
            status: .idle,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        row.configure(snapshot: matchingRenameSnap, index: 1, isInboxMode: false, displayPreferences: prefs)
        #expect(row.titleTextField.stringValue == "Modify tab layout and fix inbox")
        #expect(row.subtitleTextField.isHidden == true)
    }

    @Test("Background agent turn completions mark unread across OSC 9;4, OSC title, and JSONL log pathways when notifyWhenCompleted is enabled")
    @MainActor
    func backgroundAgentCompletionsMarkUnreadAcrossAllPathways() {
        // 1. Focused tab finishing a turn stays read.
        var focusedSM = AgentSessionStateMachine(agentKind: .agy, status: .idle)
        _ = focusedSM.applyTelemetryStatus(
            .running,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        _ = focusedSM.applyTelemetryStatus(
            .idle,
            notification: nil,
            markUnreadWhenUnfocused: true,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        #expect(focusedSM.status == .idle)
        #expect(focusedSM.hasUnreadNotification == false)

        // 2. OSC 9;4 pathway: indeterminate -> remove while unfocused marks unread when notifyWhenCompleted is true;
        //    repeated remove while idle does not, and notifyWhenCompleted == false keeps unread false.
        var progressSM = AgentSessionStateMachine(agentKind: .pi, status: .idle)
        _ = progressSM.applyProgressReport(
            state: .remove,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        #expect(progressSM.hasUnreadNotification == false)

        _ = progressSM.applyProgressReport(
            state: .indeterminate,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        _ = progressSM.applyProgressReport(
            state: .remove,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        #expect(progressSM.status == .idle)
        #expect(progressSM.hasUnreadNotification == true)

        // 3. OSC 0/2 title pathway: spinner -> ready marker while unfocused marks unread; initial ready marker does not.
        var titleSM = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        _ = titleSM.applyTitle(
            "✳ Claude Code",
            allowShellProgramsToSetTitle: false,
            hasTrackedAgent: true,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        #expect(titleSM.hasUnreadNotification == false)

        _ = titleSM.applyTitle(
            "⠋ Refactor inbox",
            allowShellProgramsToSetTitle: false,
            hasTrackedAgent: true,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        #expect(titleSM.status == .running)
        #expect(titleSM.agentTitle == "Refactor inbox")

        _ = titleSM.applyTitle(
            "✳ Refactor inbox",
            allowShellProgramsToSetTitle: false,
            hasTrackedAgent: true,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: true
        )
        #expect(titleSM.status == .idle)
        #expect(titleSM.hasUnreadNotification == true)

        // 4. JSONL log pathway on live TerminalSession (e.g. Agy PLANNER_RESPONSE DONE):
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agy-unread-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let isolatedSettings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let agySession = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: isolatedSettings
        )
        defer { agySession.terminate() }
        agySession.isTabSelected = false
        agySession.logFollower.receive(AgentLogBatch([.sessionStatus(.running)], origin: .liveLog))
        #expect(agySession.status == .running)
        #expect(agySession.hasUnreadNotification == false)

        // 5. User-cancelled turn (`markUnreadWhenUnfocused: false`) does NOT emit `.completed` or mark unread;
        //    OSC 9;4 `.remove` releases progress ownership so subsequent title/log telemetry still works;
        //    `hasCompletedTurn` stays false on a fresh idle agent and flips true once a turn finishes.
        var cancelledSM = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        #expect(cancelledSM.hasCompletedTurn == false)
        _ = cancelledSM.applyTelemetryStatus(
            .running,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        let cancelOutcome = cancelledSM.applyTelemetryStatus(
            .idle,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        #expect(cancelOutcome.notificationTrigger == nil)
        #expect(cancelledSM.hasUnreadNotification == false)
        #expect(cancelledSM.hasCompletedTurn == false)

        // OSC 9;4 `.remove` releases `.progressOSC94` authority cleanly.
        var authoritySM = AgentSessionStateMachine(agentKind: .codex, status: .idle)
        _ = authoritySM.applyProgressReport(
            state: .indeterminate,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: false
        )
        #expect(authoritySM.hasProgressOwnership == true)
        _ = authoritySM.applyProgressReport(
            state: .remove,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: false
        )
        #expect(authoritySM.hasProgressOwnership == false)
        #expect(authoritySM.hasCompletedTurn == true)
        _ = authoritySM.applyTelemetryStatus(
            .running,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: false,
            notifyWhenCompleted: false
        )
        #expect(authoritySM.status == .running)
    }

    @Test("AgentClassifier.resumedSessionID extracts resumed IDs safely across CLI styles and wrappers")
    func resumedSessionIDExtraction() {
        #expect(
            AgentClassifier.resumedSessionID(arguments: ["agy", "-r", "769d8d11-3646"], agentKind: .agy)
                == "769d8d11-3646"
        )
        #expect(
            AgentClassifier.resumedSessionID(arguments: ["agy", "--conversation=conv-abc"], agentKind: .agy)
                == "conv-abc"
        )
        #expect(
            AgentClassifier.resumedSessionID(arguments: ["env", "-u", "FOO", "claude", "--resume", "sess-99"], agentKind: .claude)
                == "sess-99"
        )
        #expect(
            AgentClassifier.resumedSessionID(arguments: ["codex", "-c", "model=o3", "resume", "thread-7"], agentKind: .codex)
                == "thread-7"
        )
        // Bare `-r` followed by another flag or path traversal must be rejected.
        #expect(
            AgentClassifier.resumedSessionID(arguments: ["agy", "-r", "--model", "pro"], agentKind: .agy) == nil
        )
        #expect(
            AgentClassifier.resumedSessionID(arguments: ["agy", "--conversation=../escape"], agentKind: .agy) == nil
        )
        // Codex `-c` is `--config`, not a resume flag.
        #expect(
            AgentClassifier.resumedSessionID(arguments: ["codex", "-c", "foo=bar"], agentKind: .codex) == nil
        )
    }

    @Test("AgentSessionStateMachine.applyLogTitle respects live OSC precedence on replay and updates two-line Agy tab via TerminalSession")
    @MainActor
    func logTitlePrecedenceAndTwoLineTabSync() {
        var sm = AgentSessionStateMachine(agentKind: .claude, status: .running)
        // Initial replay populates agentTitle when none is set.
        #expect(sm.applyLogTitle("Initial log title", isInitialReplay: true) == true)
        #expect(sm.agentTitle == "Initial log title")

        // Live OSC title wins; a subsequent replay does not overwrite an existing title.
        _ = sm.applyTitle(
            "⠋ Live OSC title",
            allowShellProgramsToSetTitle: false,
            hasTrackedAgent: true,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: false
        )
        #expect(sm.agentTitle == "Live OSC title")
        #expect(sm.applyLogTitle("Stale replay title", isInitialReplay: true) == false)
        #expect(sm.agentTitle == "Live OSC title")

        // Live log update (e.g. Claude `/rename` or Agy summarizer) updates immediately and strips matching agent prefix.
        #expect(sm.applyLogTitle("Claude Code - Renamed live title", isInitialReplay: false) == true)
        #expect(sm.agentTitle == "Renamed live title")

        // Plain shell tabs ignore log titles.
        var shellSM = AgentSessionStateMachine(agentKind: .shell, status: .idle)
        #expect(shellSM.applyLogTitle("Ignored", isInitialReplay: false) == false)
        #expect(shellSM.agentTitle == nil)

        // End-to-end TerminalSession -> TabStore -> TabRowView two-line verification for Agy:
        let session = TerminalSession(profile: TabLaunchProfile(
            agentKind: .agy,
            command: "/bin/cat",
            workingDirectory: "/tmp/openwrt"
        ))
        defer { session.terminate() }

        let store = TabStore { _ in session }
        _ = store.createTab(profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat", workingDirectory: "/tmp/openwrt"))
        session.logFollower.receive(AgentLogBatch([.sessionTitle("agy · test")], origin: .initialReplay))
        #expect(session.agentTitle == "test")
        #expect(store.snapshots.first?.agentTitle == "test")

        let row = TabRowView(tabID: session.id, theme: ThemeManager.fallbackOneDark, onRailAction: { _ in })
        row.configure(
            snapshot: store.snapshots[0],
            index: 1,
            isInboxMode: false,
            displayPreferences: .default
        )
        #expect(row.titleTextField.stringValue == "\(session.projectName) · agy")
        #expect(row.subtitleTextField.isHidden == false)
        #expect(row.subtitleTextField.stringValue == "test")

        // Live title upgrade refreshes Line 2 seamlessly while keeping Line 1 working directory intact.
        session.logFollower.receive(AgentLogBatch([.sessionTitle("Configure OpenWrt firewall")], origin: .liveLog))
        row.configure(
            snapshot: store.snapshots[0],
            index: 1,
            isInboxMode: false,
            displayPreferences: .default
        )
        #expect(row.titleTextField.stringValue == "\(session.projectName) · agy")
        #expect(row.subtitleTextField.stringValue == "Configure OpenWrt firewall")
    }
}

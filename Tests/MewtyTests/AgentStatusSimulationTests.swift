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
    }

    @Test("Classifies OSC 9/777 desktop notifications into waitingInput vs idle")
    func classifiesDesktopNotifications() {
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Approve Bash command?") == .waitingInput)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Agy", body: "Needs input to continue") == .waitingInput)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Codex", body: "Turn complete") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Pi", body: "Task finished") == .idle)
    }

    @Test("Classifies zero-hook agent screen tails across working, waitingInput, and idle prompts")
    func classifiesAgentScreenTails() {
        let permissionScreen = """
        Bash(rm -rf build)
        Do you want to proceed?
        ❯ 1. Yes
          2. Yes, and don't ask again
          3. No (Esc to cancel)
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(permissionScreen, agentKind: .claude) == .waitingInput)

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

    @Test("Simulated Hook events clear stale unread notification when resuming running state")
    @MainActor
    func hookRunningClearsStaleUnreadNotification() {
        let session = TerminalSession(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"))
        defer { session.terminate() }

        session.applyHookEvent(HookEvent(agent: .claude, event: .waitingInput, notificationMessage: "Approve edit?"))
        #expect(session.status == .waitingInput)
        #expect(session.hasUnreadNotification == true)
        #expect(session.latestNotification == "Approve edit?")

        session.applyHookEvent(HookEvent(agent: .claude, event: .running))
        #expect(session.status == .running)
        #expect(session.hasUnreadNotification == false)
        #expect(session.latestNotification == nil)

        session.applyHookEvent(HookEvent(agent: .claude, event: .idle))
        #expect(session.status == .idle)
    }

    // MARK: - Audited Settings Gap Verification

    @Test("Background Opacity < 100% clears opaque backing fills on TerminalStageView")
    @MainActor
    func backgroundOpacityClearsOpaqueStageBacking() {
        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let opaqueTheme = ThemeManager.fallbackOneDark

        stage.applyTheme(opaqueTheme, opacityPercent: 100)
        #expect(stage.layer?.backgroundColor?.alpha == 1.0)

        stage.applyTheme(opaqueTheme, opacityPercent: 80)
        #expect(stage.layer?.backgroundColor?.alpha == 0.0)

        // Inner cardClipHost (inside cardShadowHost = subviews[1], right below headerView) must also be clear
        let cardShadowHost = stage.subviews[1]
        let cardClipHost = cardShadowHost.subviews.first
        #expect(cardClipHost?.layer?.backgroundColor?.alpha == 0.0)
    }

    @Test("Agent OSC titles sanitize spinner/ready prefixes and sync into both left tab and right stage header")
    @MainActor
    func agentTitlesSyncToLeftTabAndRightStageHeader() {
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("⠋ Fix sidebar layout", agentKind: .claude) == "Fix sidebar layout")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("✳ Fix sidebar layout", agentKind: .claude) == "Fix sidebar layout")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("π - Refactor auth - Mewty", agentKind: .pi) == "Refactor auth - Mewty")
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("✳ Claude Code", agentKind: .claude) == nil)
        #expect(AgentStatusTelemetry.sanitizedAgentTitle("agy", agentKind: .agy) == nil)

        let originalAllowTitles = MewtySettings.shared.values.allowProgramsToSetTitle
        defer { MewtySettings.shared.update { $0.allowProgramsToSetTitle = originalAllowTitles } }
        MewtySettings.shared.update { $0.allowProgramsToSetTitle = false }

        let session = TerminalSession(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"))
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
            var foregroundPid: pid_t?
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
            func applyHookEvent(_: HookEvent) {}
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

    @Test("ClaudeHookInstaller honors custom CLAUDE_CONFIG_DIR and quotes paths with spaces (temp dir only)")
    func claudeHookInstallerCustomDirAndQuoting() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-hook-installer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let resolvedURL = ClaudeHookInstaller.settingsURL(claudeConfigDir: tempRoot.path)
        #expect(resolvedURL.path == tempRoot.appendingPathComponent("settings.json").path)

        let spacedBin = "/Applications/My Mewty App/Contents/Helpers/mewty-hook"
        #expect(ClaudeHookInstaller.install(hookBinaryPath: spacedBin, settingsURL: resolvedURL) == true)
        #expect(ClaudeHookInstaller.isInstalled(settingsURL: resolvedURL) == true)

        let data = try Data(contentsOf: resolvedURL)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try #require(root["hooks"] as? [String: Any])
        let stopGroups = try #require(hooks["Stop"] as? [[String: Any]])
        let stopHooks = try #require(stopGroups.first?["hooks"] as? [[String: Any]])
        let command = try #require(stopHooks.first?["command"] as? String)
        #expect(command == "\"/Applications/My Mewty App/Contents/Helpers/mewty-hook\" --agent claude")

        #expect(ClaudeHookInstaller.uninstall(settingsURL: resolvedURL) == true)
        #expect(ClaudeHookInstaller.isInstalled(settingsURL: resolvedURL) == false)
    }

    @Test("TabRowView renders Glow Dot, Minimal Dot, and Accent Bar across active and background agent states")
    @MainActor
    func tabRowViewRendersAllIndicatorStyles() {
        let originalStyle = MewtySettings.shared.values.statusIndicatorStyle
        defer { MewtySettings.shared.update { $0.statusIndicatorStyle = originalStyle } }

        let theme = ThemeManager.fallbackOneDark
        let tabID = UUID()
        let row = TabRowView(tabID: tabID, theme: theme, onSelect: { _ in })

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

        // 1. Accent Bar shows left bar even on inactive running tab
        MewtySettings.shared.update { $0.statusIndicatorStyle = .accentBar }
        row.configure(snapshot: bgRunning, oneBasedIndex: 1)
        let indicatorBar = row.subviews[0]
        let dotView = row.subviews[1]
        #expect(indicatorBar.isHidden == false)
        #expect(dotView.layer?.shadowOpacity == 0)

        // 2. Glow Dot hides left bar (on non-bar themes) and glows the running dot
        MewtySettings.shared.update { $0.statusIndicatorStyle = .glowDot }
        row.configure(snapshot: bgRunning, oneBasedIndex: 1)
        #expect(indicatorBar.isHidden == true)
        #expect((dotView.layer?.shadowOpacity ?? 0) > 0.4)

        // 3. Minimal Dot disables glow
        MewtySettings.shared.update { $0.statusIndicatorStyle = .minimalDot }
        row.configure(snapshot: bgRunning, oneBasedIndex: 1)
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
}

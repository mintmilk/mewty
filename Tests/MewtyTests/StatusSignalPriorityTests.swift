import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import MewtyCore

/// Covers which signal wins when the agent's log and its visible screen disagree.
@Suite("Status Signal Priority")
@MainActor
struct StatusSignalPriorityTests {
    // The input box stays on screen while an agent works, so it reads as idle whenever the
    // working footer is pushed out of view.
    private static let idleScreen = "Edited 3 files\n❯ \n? for shortcuts"
    private static let workingScreen = "✻ Crafting… (12s · esc to interrupt)"
    private static let approvalScreen = "Do you want to proceed?\n❯ 1. Yes\n  2. No"
    private static let questionScreen = "Which database?\n❯ 1. Postgres\n  2. SQLite"

    private func makeSession(_ agentKind: AgentKind = .claude) -> TerminalSession {
        TerminalSession(profile: TabLaunchProfile(agentKind: agentKind, command: "/bin/cat"))
    }

    private func log(_ status: AgentStatus, in session: TerminalSession) {
        session.logFollower.receive(AgentLogBatch([.sessionStatus(status)], origin: .liveLog))
    }

    private func press(_ keyCode: UInt16, characters: String, in session: TerminalSession) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ))
        session.terminalView.onPostKeyDown?(event)
    }

    @Test("A screen that looks idle cannot end a turn the log says is still going")
    func screenCannotEndLoggedTurn() {
        let session = makeSession()
        defer { session.terminate() }
        log(.running, in: session)
        session.applySimulatedScreenTail(Self.idleScreen)
        #expect(session.status == .running)

        log(.idle, in: session)
        #expect(session.status == .idle)
    }

    @Test("Leftover working text cannot restart a turn the log says is finished")
    func screenCannotReopenFinishedTurn() {
        let session = makeSession()
        defer { session.terminate() }
        log(.running, in: session)
        log(.idle, in: session)
        session.applySimulatedScreenTail(Self.workingScreen)
        #expect(session.status == .idle)
    }

    @Test("Approval prompts, which the log never records, are picked up from the screen and cleared once answered")
    func screenReportsApprovalWithinLoggedTurn() {
        let session = makeSession()
        defer { session.terminate() }
        log(.running, in: session)
        session.applySimulatedScreenTail(Self.approvalScreen)
        #expect(session.status == .waitingInput)
        session.applySimulatedScreenTail(Self.workingScreen)
        #expect(session.status == .running)
    }

    @Test("A prompt that appears after the logged turn ended can still be answered")
    func answeringLatePromptResumesWork() {
        let session = makeSession()
        defer { session.terminate() }
        log(.running, in: session)
        log(.idle, in: session)
        session.applySimulatedScreenTail(Self.approvalScreen)
        #expect(session.status == .waitingInput)
        session.applySimulatedScreenTail(Self.workingScreen)
        #expect(session.status == .running)
    }

    @Test("Browsing the options of a logged question does not make the tab look idle")
    func questionMenuStaysWaiting() throws {
        let session = makeSession()
        defer { session.terminate() }
        log(.running, in: session)
        log(.waitingInput, in: session)
        try press(125, characters: "\u{F701}", in: session)
        session.applySimulatedScreenTail(Self.questionScreen)
        #expect(session.status == .waitingInput)
    }

    @Test("After the user submits again, the screen may report a new turn before the log catches up")
    func submittingReleasesFinishedTurn() {
        let session = makeSession()
        defer { session.terminate() }
        log(.running, in: session)
        log(.idle, in: session)
        session.terminalView.onSubmitReturnKey?()
        session.applySimulatedScreenTail(Self.workingScreen)
        #expect(session.status == .running)
    }

    @Test("After the user interrupts, the screen may end the turn even if the log never does")
    func interruptingReleasesOpenTurn() throws {
        let session = makeSession(.agy)
        defer { session.terminate() }
        log(.running, in: session)
        try press(KeyCode.escape, characters: "\u{1B}", in: session)
        session.applySimulatedScreenTail(Self.idleScreen)
        #expect(session.status == .idle)
    }

    @Test("Without a log, the screen decides on its own")
    func screenDecidesWithoutLog() {
        let session = makeSession(.agy)
        defer { session.terminate() }
        for (screen, status) in [
            (Self.workingScreen, AgentStatus.running),
            (Self.approvalScreen, .waitingInput),
            (Self.workingScreen, .running),
            (Self.idleScreen, .idle),
            (Self.workingScreen, .running),
        ] {
            session.applySimulatedScreenTail(screen)
            #expect(session.status == status)
        }
    }

    @Test("Turning the log off hands the status back to the screen")
    func disablingLogReleasesTurn() {
        let settings = MewtySettings(configFileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-signal-\(UUID().uuidString)/settings.json"))
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }
        log(.running, in: session)
        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        session.syncTranscriptDiscoverySetting()
        session.applySimulatedScreenTail(Self.idleScreen)
        #expect(session.status == .idle)
    }

    @Test("Claude's record of a rejected tool cancels the turn instead of leaving it running or marking completed")
    func claudeInterruptionEndsTurn() {
        let parser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: "/logs/s.jsonl")
        func lastSignal(_ lines: String...) -> StatusSignal? {
            let events = lines.flatMap { parser.parseMainTranscriptLine($0) }
            return AgentLogBatch(events, origin: .liveLog).statuses.last
        }
        let rejection = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","is_error":true,"content":"The user doesn't want to proceed with this tool use."}]}}"#
        let marker = #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#
        let plainMarker = #"{"type":"user","message":{"role":"user","content":"[Request interrupted by user]"}}"#
        #expect(lastSignal(rejection) == .running)
        #expect(lastSignal(rejection, marker) == .idle(.cancelled))
        #expect(lastSignal(plainMarker) == .idle(.cancelled))

        // Live session receiving the interruption marker ends running WITHOUT green completion or unread alert.
        let session = makeSession(.claude)
        defer { session.terminate() }
        session.isTabSelected = false
        log(.running, in: session)
        session.logFollower.receive(AgentLogBatch(parser.parseMainTranscriptLine(plainMarker), origin: .liveLog))
        #expect(session.status == .idle)
        #expect(!session.hasCompletedTurn)
        #expect(!session.hasUnreadNotification)
    }

    // MARK: - Screen monitor

    private func waitUntil(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @MainActor
    private final class FakeScreen {
        var text: String
        init(_ text: String) { self.text = text }
    }

    private func makeSession(_ agentKind: AgentKind = .claude, showing screen: FakeScreen) -> TerminalSession {
        TerminalSession(
            profile: TabLaunchProfile(agentKind: agentKind, command: "/bin/cat"),
            screenTextProvider: { screen.text }
        )
    }

    @Test("A turn started by the log is watched for approval prompts")
    func loggedTurnIsWatchedForApprovals() async throws {
        let screen = FakeScreen(Self.workingScreen)
        let session = makeSession(showing: screen)
        defer { session.terminate() }
        log(.running, in: session)
        screen.text = Self.approvalScreen
        #expect(try await waitUntil { session.status == .waitingInput })
    }

    @Test("Interrupting ends the turn once the screen shows it, without counting as finished work")
    func interruptionIsNotACompletion() async throws {
        let screen = FakeScreen(Self.idleScreen)
        let session = makeSession(.agy, showing: screen)
        defer { session.terminate() }
        log(.running, in: session)
        try press(KeyCode.escape, characters: "\u{1B}", in: session)
        #expect(try await waitUntil { session.status == .idle })
        #expect(!session.hasCompletedTurn)
        #expect(!session.hasUnreadNotification)
    }

    @Test("Screen idle never marks completed when log tracking is enabled, defers to open logged turns, and only completes when log tracking is disabled")
    func monitorDefersToOpenLoggedTurn() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logEnabledSettings = MewtySettings(configFileURL: tempDir.appendingPathComponent("log-on.json"))
        let logDisabledSettings = MewtySettings(configFileURL: tempDir.appendingPathComponent("log-off.json"))
        logDisabledSettings.update { $0.autoDiscoverTranscriptPrompts = false }

        let screen = FakeScreen(Self.idleScreen)
        let presenter = PresenterSpy()
        let logged = TerminalSession(
            profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"),
            settings: logEnabledSettings,
            presenter: presenter,
            isAppActiveProvider: { false },
            screenTextProvider: { screen.text }
        )
        let logTrackedUnopened = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: logEnabledSettings,
            presenter: presenter,
            isAppActiveProvider: { false },
            screenTextProvider: { screen.text }
        )
        let unlogged = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: logDisabledSettings,
            isAppActiveProvider: { false },
            screenTextProvider: { screen.text }
        )
        defer {
            logged.terminate()
            logTrackedUnopened.terminate()
            unlogged.terminate()
        }
        logged.isTabSelected = false
        logTrackedUnopened.isTabSelected = false
        unlogged.isTabSelected = false

        log(.running, in: logged)
        logTrackedUnopened.applySimulatedScreenTail(Self.workingScreen)
        logTrackedUnopened.terminalDidUpdateScrollbar(TerminalScrollbar(total: 100, offset: 60, len: 40))
        unlogged.applySimulatedScreenTail(Self.workingScreen)
        unlogged.terminalDidUpdateScrollbar(TerminalScrollbar(total: 100, offset: 60, len: 40))

        #expect(try await waitUntil { unlogged.status == .idle && logTrackedUnopened.status == .idle })
        #expect(unlogged.hasCompletedTurn)
        // With log tracking enabled, screen idle NEVER declares `.completed` or alerts.
        #expect(!logTrackedUnopened.hasCompletedTurn)
        #expect(!logTrackedUnopened.hasUnreadNotification)
        #expect(presenter.notifications.isEmpty)
        // Open logged turn stays running regardless of idle-looking screen.
        #expect(logged.status == .running)
    }

    @Test("An open logged turn is trusted even if the screen looks idle for a long time; unlogged turns still confirm after two readings")
    func openLogIsTrustedWhileScreenLooksIdle() {
        let start = ContinuousClock.now
        func at(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }

        var unlogged = ScreenIdleConfirmation()
        let unloggedReadings = [0, 2].map {
            unlogged.confirm(isTurnOpenInLog: false, lastLogStatusAt: nil, at: at($0))
        }
        #expect(unloggedReadings == [false, true])

        var logged = ScreenIdleConfirmation()
        let loggedReadings = [0, 20, 30, 60, 120].map {
            logged.confirm(isTurnOpenInLog: true, lastLogStatusAt: nil, at: at($0))
        }
        #expect(loggedReadings == [false, false, false, false, false])

        // Once the open turn is released (e.g. Esc / tracking disabled), two idle readings confirm normally.
        let afterRelease = [121, 123].map {
            logged.confirm(isTurnOpenInLog: false, lastLogStatusAt: nil, at: at($0))
        }
        #expect(afterRelease == [false, true])
    }

    @Test("Agy bottom screen with custom two-line Cooking statusline and always-visible prompt reads as running")
    func agyCustomStatuslineReadsAsRunning() {
        let screenWithCustomStatusline = """
        Edited docs/FIGURE_DRIVEN_ANALYSIS_PLAN.md
        ─────────────────────────────────────────────
        ❯ 
        ─────────────────────────────────────────────
        Cooking 1m 12s…
        Gemini Neon (XHigh) | Mode: accept-edits | Ctx 45.2% | 5h 10.0% (4h59m)
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(screenWithCustomStatusline, agentKind: .agy) == .running)

        let screenWithSpinnerAboveInput = """
        ⠋ Generating edits...
        Step 2 of 4: Sync design docs
        ─────────────────────────────────────────────
        ❯ 
        ─────────────────────────────────────────────
        Type a message...
        Gemini Neon (XHigh) | Mode: accept-edits | Ctx 45.2%
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(screenWithSpinnerAboveInput, agentKind: .agy) == .running)

        let idleAfterDone = """
        All edits applied.
        ─────────────────────────────────────────────
        ❯ 
        ─────────────────────────────────────────────
        Cooked for 1m 12s · done 19:12
        Gemini Neon (XHigh) | Mode: accept-edits | Ctx 45.2%
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(idleAfterDone, agentKind: .agy) == .idle)
    }

    @Test("Transient ⚑ attention titles are debounced on auto-approval and sustained ones recover immediately when cleared")
    func agyTitleAttentionDebounceAndRecovery() async throws {
        let presenter = PresenterSpy()
        let screen = FakeScreen(Self.workingScreen)
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            presenter: presenter,
            isAppActiveProvider: { false },
            screenTextProvider: { screen.text }
        )
        defer { session.terminate() }
        session.isTabSelected = false
        session.titleAttentionDebounceDuration = .milliseconds(80)

        log(.running, in: session)
        session.terminalDidChangeTitle("Antigravity CLI · Sync plan")
        #expect(session.status == .running)

        // 1. Brief ⚑ title cleared by accept-edits auto-approval within debounce window:
        //    must NEVER turn red or send a waiting notification.
        session.terminalDidChangeTitle("⚑ 1 needs you · Antigravity CLI · Sync plan")
        #expect(session.status == .running)
        try await Task.sleep(for: .milliseconds(20))
        session.terminalDidChangeTitle("Antigravity CLI · Sync plan")
        try await Task.sleep(for: .milliseconds(120))
        #expect(session.status == .running)
        #expect(presenter.notifications.isEmpty)

        // 2. Sustained ⚑ title survives debounce -> turns red and notifies;
        //    clearing ⚑ back to a plain title immediately restores `.running` (since log turn is open)
        //    and withdraws the main waiting banner.
        session.terminalDidChangeTitle("⚑ 1 needs you · Antigravity CLI · Sync plan")
        #expect(try await waitUntil { session.status == .waitingInput })
        #expect(presenter.notifications.count == 1)
        let clearsBefore = presenter.clearMainCount

        session.terminalDidChangeTitle("Antigravity CLI · Sync plan")
        #expect(session.status == .running)
        #expect(session.hasUnreadNotification == false)
        #expect(presenter.clearMainCount > clearsBefore)
    }

    @Test("A terminal bell on a visibly running screen does not force red, and live output recovers stuck inferred waiting")
    func bellRespectsWorkingScreenAndOutputRecoversInferredWaiting() {
        let screen = FakeScreen(Self.workingScreen)
        let session = makeSession(.agy, showing: screen)
        defer { session.terminate() }

        log(.running, in: session)
        session.terminalDidRingBell()
        #expect(session.status == .running)

        // If an inferred waiting prompt got stuck while the screen actually returned to working,
        // live scrollback growth immediately restores `.running`.
        session.applyScreenSignal(.waitingInput)
        #expect(session.status == .waitingInput)
        session.terminalDidUpdateScrollbar(TerminalScrollbar(total: 120, offset: 80, len: 40))
        #expect(session.status == .running)

        // Explicit logged `ask_question` waiting is NOT overridden by scrollback output.
        log(.waitingInput, in: session)
        #expect(session.status == .waitingInput)
        session.terminalDidUpdateScrollbar(TerminalScrollbar(total: 125, offset: 85, len: 40))
        #expect(session.status == .waitingInput)
    }

    @Test("A stronger signal still wins, and the screen cannot contradict what the log said meanwhile")
    func logIsRememberedWhileOutranked() {
        var machine = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        func title(_ text: String) {
            _ = machine.applyTitle(
                text, allowShellProgramsToSetTitle: false,
                context: .init(isTabSelected: true, isAppActive: true, notifyWhenWaitingInput: false)
            )
        }
        func report(_ signal: StatusSignal, from source: TelemetrySource) {
            _ = machine.applyTelemetry(
                signal, from: source,
                context: .init(isTabSelected: true, isAppActive: true, notifyWhenWaitingInput: false)
            )
        }

        title("⠋ Fix parser")
        report(.idle(.completed), from: .log)
        #expect(machine.status == .running)
        title("✳ Fix parser")
        #expect(machine.status == .idle)
        report(.running, from: .inferred)
        #expect(machine.status == .idle)
        report(.running, from: .log)
        #expect(machine.status == .running)
    }

    @Test("A title spinner from before a progress report no longer counts once the report ends")
    func progressSupersedesEarlierSpinner() {
        var machine = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        func title(_ text: String) {
            _ = machine.applyTitle(
                text, allowShellProgramsToSetTitle: false,
                context: .init(isTabSelected: true, isAppActive: true, notifyWhenWaitingInput: false)
            )
        }
        func progress(_ state: TerminalProgressState) {
            _ = machine.applyProgressReport(
                state: state, context: .init(isTabSelected: true, isAppActive: true, notifyWhenWaitingInput: false)
            )
        }

        title("⠋ Fix parser")
        progress(.indeterminate)
        title("✳ Fix parser")
        progress(.remove)
        #expect(machine.status == .idle)
        #expect(machine.authority == .none)

        // A plain title ends a turn only if it replaces a spinner, and there has been none since.
        _ = machine.applyTelemetry(
            .running, from: .log,
            context: .init(isTabSelected: true, isAppActive: true, notifyWhenWaitingInput: false)
        )
        title("Fix parser")
        #expect(machine.status == .running)

        title("⠙ Fix parser")
        #expect(machine.authority == .titleSpinner)
        title("Fix parser")
        #expect(machine.status == .idle)
    }

    @Test("A Pi failure arriving before the spinner cannot be dismissed by a pending Return probe")
    func earlyPiFailure() async throws {
        let session = makeSession(.pi, showing: FakeScreen("Error\n──────────────────────"))
        defer { session.terminate() }
        session.terminalView.onSubmitReturnKey?()
        session.logFollower.receive(AgentLogBatch([.sessionRequestFailed], origin: .liveLog))
        #expect(session.status == .running)
        try await Task.sleep(for: .milliseconds(450))
        #expect(session.status == .running)
        #expect(!session.hasCompletedTurn)
        log(.idle, in: session)
        #expect(session.hasCompletedTurn)
    }

    @Test("Pi request failure stays running across retries, alerts once on final stop, cancels on Esc, and clears red dot on any key")
    func piRequestFailureRetriesStopsEscAndAnyKeyDismissal() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update {
            $0.notifyWhenWaitingInput = true
            $0.notifyWhenCompleted = true
        }

        let parser = PiLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/pi-session.jsonl")
        let errorLine = #"{"type":"message","timestamp":"2026-12-30T10:00:02Z","message":{"role":"assistant","stopReason":"error","content":[]}}"#
        let doneLine = #"{"type":"message","timestamp":"2026-12-30T10:00:08Z","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"All set"}]}}"#

        func feedPi(_ line: String, to session: TerminalSession) {
            let events = parser.parseMainTranscriptLine(line)
            session.logFollower.receive(AgentLogBatch(events, origin: .liveLog))
        }

        func makePiSession(showing screen: FakeScreen, presenter: PresenterSpy) -> TerminalSession {
            let session = TerminalSession(
                profile: TabLaunchProfile(agentKind: .pi, command: "/bin/cat"),
                settings: settings,
                presenter: presenter,
                isAppActiveProvider: { false },
                screenTextProvider: { screen.text }
            )
            session.isTabSelected = false
            return session
        }

        // 1. Fails twice while retrying, then succeeds -> stays running throughout and notifies once on completion.
        do {
            let screen = FakeScreen("── ⠹ Working ─────────")
            let presenter = PresenterSpy()
            let session = makePiSession(showing: screen, presenter: presenter)
            defer { session.terminate() }

            session.applySimulatedScreenTail(screen.text)
            session.terminalDidUpdateScrollbar(TerminalScrollbar(total: 100, offset: 60, len: 40))
            #expect(session.status == .running)

            screen.text = "── ⠋ Retrying (1/3) in 2s... ──────"
            feedPi(errorLine, to: session)
            #expect(session.status == .running)
            #expect(presenter.notifications.isEmpty)

            try await Task.sleep(for: .milliseconds(900))
            #expect(session.status == .running)
            #expect(presenter.notifications.isEmpty)

            screen.text = "── ⠙ Retrying (2/3) in 4s... ──────"
            feedPi(errorLine, to: session)
            #expect(session.status == .running)
            #expect(presenter.notifications.isEmpty)

            screen.text = "All set\n──────────────────────"
            feedPi(doneLine, to: session)
            #expect(session.status == .idle)
            #expect(session.hasCompletedTurn == true)
            #expect(presenter.notifications.count == 1)
            #expect(presenter.notifications.first?.trigger == .completed(message: nil))
        }

        // 2 & 4. Fails and stops -> red dot + single "Stopped on an error" notification; any key clears red dot.
        do {
            let screen = FakeScreen("── ⠹ Working ─────────")
            let presenter = PresenterSpy()
            let session = makePiSession(showing: screen, presenter: presenter)
            defer { session.terminate() }

            session.applySimulatedScreenTail(screen.text)
            session.terminalDidUpdateScrollbar(TerminalScrollbar(total: 100, offset: 60, len: 40))
            #expect(session.status == .running)

            feedPi(errorLine, to: session)
            #expect(session.status == .running)
            screen.text = "Error: API overloaded\n──────────────────────"

            #expect(try await waitUntil { session.status == .waitingInput })
            #expect(session.latestNotification == "Stopped on an error")
            #expect(presenter.notifications.count == 1)
            #expect(presenter.notifications.first?.trigger == .waitingInput(message: "Stopped on an error"))
            let dotBeforeKey = StatusDotPresentation.forTab(
                status: session.status,
                agentKind: session.agentKind,
                hasCompletedTurn: session.hasCompletedTurn
            )
            #expect(dotBeforeKey == .attention)

            // Pressing any key dismisses the error state and clears the red dot.
            try press(0, characters: "a", in: session)
            #expect(try await waitUntil { session.status == .idle })
            #expect(session.hasUnreadNotification == false)
            let dotAfterKey = StatusDotPresentation.forTab(
                status: session.status,
                agentKind: session.agentKind,
                hasCompletedTurn: session.hasCompletedTurn
            )
            #expect(dotAfterKey != .attention)
        }

        // Return counts as a key too, also with nothing typed.
        do {
            let screen = FakeScreen("── ⠹ Working ─────────")
            let session = makePiSession(showing: screen, presenter: PresenterSpy())
            defer { session.terminate() }
            session.applySimulatedScreenTail(screen.text)
            session.terminalDidUpdateScrollbar(TerminalScrollbar(total: 100, offset: 60, len: 40))
            feedPi(errorLine, to: session)
            screen.text = "Error: API overloaded\n──────────────────────"
            #expect(try await waitUntil { session.status == .waitingInput })
            session.terminalView.onWillSubmitReturnKey?()
            session.terminalView.onSubmitReturnKey?()
            #expect(try await waitUntil { session.status == .idle })
        }

        // 3. Pressing Esc during retry returns to idle without alert or completion mark.
        do {
            let screen = FakeScreen("── ⠋ Retrying (1/3) in 2s... ──────")
            let presenter = PresenterSpy()
            let session = makePiSession(showing: screen, presenter: presenter)
            defer { session.terminate() }

            session.applySimulatedScreenTail(screen.text)
            session.terminalDidUpdateScrollbar(TerminalScrollbar(total: 100, offset: 60, len: 40))
            feedPi(errorLine, to: session)
            #expect(session.status == .running)

            screen.text = "──────────────────────"
            try press(KeyCode.escape, characters: "\u{1B}", in: session)
            #expect(try await waitUntil { session.status == .idle })
            #expect(session.hasCompletedTurn == false)
            #expect(presenter.notifications.isEmpty)
        }
    }

    @Test("A Claude turn that ends on an API error needs attention, whichever of log and terminal says so first")
    func claudeAPIErrorNeedsAttention() async throws {
        func line(stopReason: String, isError: Bool) -> String {
            #"{"type":"assistant","timestamp":"2026-12-30T10:00:02Z","isApiErrorMessage":\#(isError),"message":{"role":"assistant","stop_reason":"\#(stopReason)","content":[{"type":"text","text":"API Error"}]}}"#
        }
        let parser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/claude-session.jsonl")
        #expect(parser.parseMainTranscriptLine(line(stopReason: "stop_sequence", isError: true)) == [.sessionStoppedOnError])
        #expect(parser.parseMainTranscriptLine(line(stopReason: "stop_sequence", isError: false)) == [.sessionStatus(.idle)])
        // Claude carries on by itself.
        #expect(parser.parseMainTranscriptLine(line(stopReason: "tool_use", isError: true)) == [.sessionStatus(.running)])

        let unfocused = AttentionContext(
            isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true
        )
        let expected = AgentNotificationTrigger.waitingInput(message: "Stopped on an error")
        let fail: (inout AgentSessionStateMachine) -> AgentStatusTransitionOutcome = {
            $0.applyTelemetry(.idle(.stoppedOnError), from: .log, context: unfocused)
        }
        let title: (inout AgentSessionStateMachine, String) -> AgentStatusTransitionOutcome = {
            $0.applyTitle($1, allowShellProgramsToSetTitle: false, context: unfocused)
        }

        // The log alone, and then a title that would otherwise count as done.
        var machine = AgentSessionStateMachine(agentKind: .claude)
        _ = machine.applyTelemetry(.running, from: .log, context: unfocused)
        #expect(fail(&machine).notificationTrigger == expected)
        #expect(title(&machine, "✳ Ready").notificationTrigger == nil)
        #expect(machine.status == .waitingInput)
        #expect(!machine.hasCompletedTurn)
        // Once dismissed, it stays dismissed.
        _ = machine.applyTelemetry(.idle(.cancelled), context: unfocused)
        _ = title(&machine, "✳ Still ready")
        #expect(machine.status == .idle)

        // The log while the title still spins.
        machine = AgentSessionStateMachine(agentKind: .claude)
        _ = title(&machine, "⠋ Working")
        #expect(fail(&machine).notificationTrigger == nil)
        #expect(machine.status == .running)
        #expect(title(&machine, "✳ Ready").notificationTrigger == expected)
        #expect(!machine.hasCompletedTurn)

        // The log while a progress bar is up.
        machine = AgentSessionStateMachine(agentKind: .claude)
        _ = machine.applyProgressReport(state: .indeterminate, context: unfocused)
        #expect(fail(&machine).notificationTrigger == nil)
        #expect(machine.applyProgressReport(state: .remove, context: unfocused).notificationTrigger == expected)
        #expect(!machine.hasCompletedTurn)

        // The title before the log.
        machine = AgentSessionStateMachine(agentKind: .claude)
        _ = title(&machine, "⠋ Working")
        _ = title(&machine, "✳ Ready")
        #expect(fail(&machine).notificationTrigger == expected)
        #expect(machine.status == .waitingInput)

        // Any key counts as having seen it.
        let session = makeSession(showing: FakeScreen("❯ "))
        defer { session.terminate() }
        session.logFollower.receive(AgentLogBatch([.sessionStoppedOnError], origin: .liveLog))
        #expect(session.status == .waitingInput)
        try press(0, characters: "a", in: session)
        #expect(try await waitUntil { session.status == .idle })
    }

    @Test("Esc followed by log completion still alerts, while Esc followed only by screen or title idle counts as cancelled")
    func escFollowedByLogCompletionAlertsWhileScreenOrTitleIdleCancels() {
        let unfocused = AttentionContext(
            isTabSelected: false,
            isAppActive: false,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )

        // 1. Esc (e.g. closing an in-TUI menu) + explicit completion from log -> completes and alerts!
        var logMachine = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        _ = logMachine.applyTelemetry(.running, from: .log, context: unfocused)
        logMachine.noteUserInterruption()
        let logOutcome = logMachine.applyTelemetry(.idle(.completed), from: .log, context: unfocused)
        #expect(logMachine.status == .idle)
        #expect(logMachine.hasCompletedTurn == true)
        #expect(logOutcome.notificationTrigger == .completed(message: nil))
        #expect(logMachine.hasUnreadNotification == true)

        // 2. Esc + inferred screen idle -> treated as cancelled, no alert.
        var screenMachine = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        _ = screenMachine.applyTelemetry(.running, from: .inferred, context: unfocused)
        screenMachine.noteUserInterruption()
        let screenOutcome = screenMachine.applyTelemetry(.idle(.completed), from: .inferred, context: unfocused)
        #expect(screenMachine.status == .idle)
        #expect(screenMachine.hasCompletedTurn == false)
        #expect(screenOutcome.notificationTrigger == nil)
        #expect(screenMachine.hasUnreadNotification == false)

        // 3. Esc + title spinner clearing -> treated as cancelled, no alert.
        var titleMachine = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        _ = titleMachine.applyTitle("⠋ Working", allowShellProgramsToSetTitle: false, context: unfocused)
        titleMachine.noteUserInterruption()
        let titleOutcome = titleMachine.applyTitle("✳ Ready", allowShellProgramsToSetTitle: false, context: unfocused)
        #expect(titleMachine.status == .idle)
        #expect(titleMachine.hasCompletedTurn == false)
        #expect(titleOutcome.notificationTrigger == nil)
        #expect(titleMachine.hasUnreadNotification == false)
    }

    @Test("Return inside an idle Agy TUI with an attached transcript does not clear loggedTurn, force running, or start screen polling")
    func returnInTUIWithAttachedLogDoesNotForceRunningOrPollScreen() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let transcriptURL = tempDir.appendingPathComponent("transcript.jsonl")
        try "".write(to: transcriptURL, atomically: true, encoding: .utf8)

        let screen = FakeScreen("❯ Run forensic audit\n⠋ 1 background task running")
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: settings,
            screenTextProvider: { screen.text }
        )
        defer { session.terminate() }

        session.logFollower.follow(transcriptPath: transcriptURL.path, agentKind: .agy)
        log(.running, in: session)
        // Normal open Agy turn with attached transcript does not need screen reads at all.
        #expect(session.screenMonitorModeWhileRunning == nil)
        #expect(session.screenMonitor.isRunning == false)

        // Failed request temporarily re-enables periodic screen monitoring to confirm whether retries stop.
        session.logFollower.receive(AgentLogBatch([.sessionRequestFailed], origin: .liveLog))
        #expect(session.screenMonitorModeWhileRunning == .periodic)

        // Turn recovers and finishes cleanly.
        log(.running, in: session)
        #expect(session.screenMonitorModeWhileRunning == nil)
        #expect(session.screenMonitor.isRunning == false)
        log(.idle, in: session)
        #expect(session.status == .idle)
        #expect(session.hasCompletedTurn == true)

        // Pressing Return (e.g. entering `/tasks` or selecting a background command to view) and Esc
        // to exit must NOT wipe loggedTurn or flip status to `.running` from screen text.
        session.terminalView.onWillSubmitReturnKey?()
        session.terminalView.onSubmitReturnKey?()
        session.applySimulatedScreenTail(screen.text)
        try press(KeyCode.escape, characters: "\u{1B}", in: session)
        try await Task.sleep(for: .milliseconds(350))

        #expect(session.status == .idle)
        #expect(session.hasCompletedTurn == true)

        // A genuine new prompt written to the transcript still transitions immediately via log.
        log(.running, in: session)
        #expect(session.status == .running)
    }

    @Test("Claude logged turn runs one settled approval check and stops polling during silent thinking, then re-checks once on new output")
    func claudeLoggedTurnUsesSingleSettledCheckWithoutPollingLoop() async throws {
        let screen = FakeScreen(Self.workingScreen)
        let session = makeSession(.claude, showing: screen)
        defer { session.terminate() }

        log(.running, in: session)
        #expect(session.screenMonitorModeWhileRunning == .singleSettledCheck)
        #expect(session.screenMonitor.isRunning == true)

        // Once the single settled check completes on a working screen, the monitor stops completely
        // instead of keeping a 1.2s-8s polling loop alive while Claude thinks silently.
        #expect(try await waitUntil { !session.screenMonitor.isRunning })
        #expect(session.status == .running)

        // When Claude prints an approval prompt (scrollback update), one debounced check catches it.
        screen.text = Self.approvalScreen
        session.terminalDidUpdateScrollbar(TerminalScrollbar(total: 120, offset: 80, len: 40))
        #expect(try await waitUntil { session.status == .waitingInput })
        #expect(session.screenMonitor.isRunning == false)
    }
}

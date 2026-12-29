import Darwin
import Foundation
import GhosttyTerminal
import Testing
@testable import MewtyCore

/// Covers what a tab knows about one agent process, and that none of it leaks into the next one.
@Suite("Agent Run")
@MainActor
final class AgentRunTests {
    private let directory: URL
    private let settings: MewtySettings
    private let presenter = PresenterSpy()

    // Two processes that outlive the test, so exit watching never fires on its own.
    private let firstPID = getpid()
    private let secondPID = getppid()

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agent-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        settings = MewtySettings(configFileURL: directory.appendingPathComponent("settings.json"))
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeSession(launching agentKind: AgentKind) -> TerminalSession {
        TerminalSession(
            profile: TabLaunchProfile(agentKind: agentKind, command: "/bin/cat"),
            settings: settings,
            presenter: presenter,
            isAppActiveProvider: { false }
        )
    }

    private func makeTranscript(_ name: String) throws -> String {
        let url = directory.appendingPathComponent("\(name).jsonl")
        try "{}\n".write(to: url, atomically: true, encoding: .utf8)
        return PathUtils.canonicalPath(url.path)
    }

    /// Feeds the session what a foreground process inspection would have found.
    private func inspect(
        _ session: TerminalSession,
        finds agentKind: AgentKind?,
        pid: pid_t? = nil,
        startedAt: Date? = nil,
        transcript: String? = nil,
        resumedSessionID: String? = nil,
        current: CurrentTranscript = .unknown,
        afterCommandFinished: Bool = false
    ) {
        session.applyForegroundInspection(
            ForegroundProbe.Result(
                inspection: ForegroundInspection(
                    foregroundPID: firstPID,
                    workingDirectory: nil,
                    detectedAgent: agentKind,
                    agentPID: pid,
                    agentStartTime: startedAt,
                    isResumingSession: resumedSessionID != nil,
                    resumedSessionID: resumedSessionID,
                    foregroundProcess: nil
                ),
                isWatchedAgentAlive: true,
                workingDirectory: nil,
                project: nil,
                discoveredTranscriptPath: transcript,
                didAttemptTranscriptDiscovery: transcript != nil,
                currentTranscript: current
            ),
            triggeredByCommandFinished: afterCommandFinished
        )
    }

    private func reportAgentGone(_ session: TerminalSession) {
        session.applyForegroundInspection(
            ForegroundProbe.Result(
                inspection: nil,
                isWatchedAgentAlive: false,
                workingDirectory: nil,
                project: nil,
                discoveredTranscriptPath: nil,
                didAttemptTranscriptDiscovery: false
            ),
            triggeredByCommandFinished: false
        )
    }

    /// Leaves the tab blocked on a prompt with history, a waiting subagent, and unread alerts.
    private func makeBusy(_ session: TerminalSession) {
        session.mergePromptEntries([PromptHistoryEntry(id: "p1", text: "Refactor the parser")])
        session.subagentTracker.apply([.updated(.waitingInput(id: "sub"))], origin: .liveLog)
        session.terminalDidRequestDesktopNotification(title: "Claude", body: "Approve rm -rf?")
        #expect(session.status == .waitingInput)
        #expect(session.hasUnreadNotification)
    }

    @Test("A log that is created only once a turn is under way is still looked for")
    func lateLog() async throws {
        let session = makeSession(launching: .agy)
        defer { session.terminate() }
        func beginTurn() {
            session.applyScreenStatus(.idle, markUnreadWhenUnfocused: false)
            session.inspections.cancel()
            session.applyScreenStatus(.running, markUnreadWhenUnfocused: false)
            #expect(session.status == .running)
        }

        inspect(session, finds: .agy, pid: firstPID)
        beginTurn()
        #expect(session.inspections.isPending)
        // A single look in between does not end the search.
        session.scheduleForegroundInspection(InspectionPolicy([0], yieldsToLonger: true))
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.inspections.isPending)

        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        beginTurn()
        #expect(!session.inspections.isPending)

        settings.update { $0.autoDiscoverTranscriptPrompts = true }
        inspect(session, finds: .agy, pid: firstPID, transcript: try makeTranscript("late"))
        beginTurn()
        #expect(!session.inspections.isPending)
    }

    @Test("Quitting an agent back to the shell forgets the whole run, and its transcript is not picked up again")
    func returningToShellForgetsTheRun() throws {
        let session = makeSession(launching: .shell)
        defer { session.terminate() }
        let transcript = try makeTranscript("sess-1")

        inspect(session, finds: .claude, pid: firstPID, transcript: transcript)
        #expect(session.agentKind == .claude)
        #expect(session.trackedAgentPID == firstPID)
        #expect(session.transcriptPath == transcript)
        #expect(session.sessionID == "sess-1")
        #expect(session.logFollower.transcriptPath == transcript)
        makeBusy(session)

        let clearsBefore = presenter.clearCount
        inspect(session, finds: nil, afterCommandFinished: true)
        #expect(session.agentKind == .shell)
        #expect(session.trackedAgentPID == nil)
        #expect(session.transcriptPath == nil)
        #expect(session.sessionID == nil)
        #expect(!session.isResumingSession)
        #expect(session.status == .idle)
        #expect(!session.hasUnreadNotification)
        #expect(session.latestNotification == nil)
        #expect(session.subagents.isEmpty)
        #expect(session.logFollower.transcriptPath == nil)
        #expect(presenter.clearCount == clearsBefore + 1)

        inspect(session, finds: .claude, pid: firstPID, transcript: transcript)
        #expect(session.transcriptPath == nil)
        let next = try makeTranscript("sess-2")
        inspect(session, finds: .claude, pid: firstPID, transcript: next)
        #expect(session.transcriptPath == next)
        #expect(session.sessionID == "sess-2")
        #expect(session.promptHistory.isEmpty)
    }

    @Test("A tab follows its agent to another conversation and back once the agent says so")
    func followsTheAgentsOwnRecord() throws {
        let session = makeSession(launching: .claude)
        defer { session.terminate() }
        var claimed: Set<String> = []
        session.claimedTranscriptPathsProvider = { _ in claimed }
        let (guess, first, second) = (try makeTranscript("guess"), try makeTranscript("first"), try makeTranscript("second"))

        // The agent was told to fork a session, so the ID on its command line is not the one it is on.
        inspect(session, finds: .claude, pid: firstPID, resumedSessionID: "original", current: .notWrittenYet)
        #expect(session.transcriptPath == nil)
        inspect(session, finds: .claude, pid: firstPID, transcript: guess, resumedSessionID: "original")
        #expect(session.transcriptPath == guess)

        inspect(session, finds: .claude, pid: firstPID, resumedSessionID: "original", current: .at(first))
        #expect(session.transcriptPath == first)
        #expect(session.logFollower.transcriptPath == first)
        #expect(session.sessionID == "first")
        makeBusy(session)

        // Looking again changes nothing, nor does a session that has no log yet or that another tab shows.
        claimed = [second]
        for current in [CurrentTranscript.at(first), .notWrittenYet, .unknown, .at(second)] {
            inspect(session, finds: .claude, pid: firstPID, resumedSessionID: "original", current: current)
            #expect(session.transcriptPath == first)
            #expect(session.sessionID == "first")
            #expect(session.promptHistory.count == 1)
            #expect(session.subagents.count == 1)
        }

        claimed = []
        inspect(session, finds: .claude, pid: firstPID, current: .at(second))
        #expect(session.transcriptPath == second)
        #expect(session.logFollower.transcriptPath == second)
        #expect(session.sessionID == "second")
        #expect(session.promptHistory.isEmpty)
        #expect(session.subagents.isEmpty)

        inspect(session, finds: .claude, pid: firstPID, current: .at(first))
        #expect(session.transcriptPath == first)

        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        inspect(session, finds: .claude, pid: firstPID, current: .at(second))
        #expect(session.transcriptPath == first)
    }

    @Test("Replacing one agent with another keeps no identity, history, or pending request from the first")
    func replacedAgentLeavesNothingBehind() throws {
        let session = makeSession(launching: .claude)
        defer { session.terminate() }
        inspect(session, finds: .claude, pid: firstPID, transcript: try makeTranscript("old"), resumedSessionID: "old")
        #expect(session.isResumingSession)
        makeBusy(session)

        inspect(session, finds: .pi, pid: secondPID)
        #expect(session.agentKind == .pi)
        #expect(session.trackedAgentPID == secondPID)
        #expect(session.transcriptPath == nil)
        #expect(session.sessionID == nil)
        #expect(!session.isResumingSession)
        #expect(session.promptHistory.isEmpty)
        #expect(session.subagents.isEmpty)
        #expect(!session.hasCompletedTurn)
        #expect(session.status == .idle)
        #expect(!session.hasUnreadNotification)
        #expect(session.latestNotification == nil)
    }

    @Test("A resumed conversation lists a subagent as running only if this agent process can be running it")
    func subagentsOfAnEarlierProcess() async throws {
        let launched = Date(timeIntervalSinceNow: -3600)
        let transcript = directory.appendingPathComponent("s.jsonl")
        let log = directory.appendingPathComponent("s/subagents/agent-a.jsonl")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: launched)
        try Data((#"{"type":"user","timestamp":"\#(stamp)","toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"a"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"call-a","content":"ok"}]}}"# + "\n").utf8).write(to: transcript)
        try Data((#"{"type":"user","timestamp":"\#(stamp)","message":{"role":"user","content":"Look"}}"# + "\n").utf8).write(to: log)
        try FileManager.default.setAttributes([.modificationDate: launched + 60], ofItemAtPath: log.path)

        for (startedAt, expected) in [(launched - 60, SubagentState.running), (launched + 600, .done)] {
            let session = makeSession(launching: .claude)
            defer { session.terminate() }
            inspect(session, finds: .claude, pid: firstPID, startedAt: startedAt, transcript: transcript.path)
            for _ in 0 ..< 300 where session.subagents.map(\.state) != [expected] {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(session.subagents.map(\.state) == [expected])
        }
    }

    @Test("A replacement agent that is already working is still shown as running")
    func replacementKeepsRunningStatus() {
        let session = makeSession(launching: .claude)
        defer { session.terminate() }
        inspect(session, finds: .claude, pid: firstPID)
        session.terminalDidReportProgress(state: .indeterminate, percent: nil)

        inspect(session, finds: .claude, pid: secondPID)
        #expect(session.status == .running)
    }

    @Test("An agent tab whose process exits stays an agent tab with its finished subagents still listed")
    func exitedLaunchAgentKeepsFinishedSubagents() throws {
        let session = makeSession(launching: .claude)
        defer { session.terminate() }
        inspect(session, finds: .claude, pid: firstPID, transcript: try makeTranscript("sess"))
        makeBusy(session)

        reportAgentGone(session)
        #expect(session.agentKind == .claude)
        #expect(session.trackedAgentPID == nil)
        #expect(session.transcriptPath == nil)
        #expect(session.sessionID == nil)
        #expect(session.status == .idle)
        #expect(!session.hasUnreadNotification)
        #expect(session.subagents.map(\.id) == ["sub"])
        #expect(session.subagents.allSatisfy { $0.isFinished })
    }

    @Test("Alerts raised for one run do not silence the same alerts in the next")
    func nextRunAnnouncesItsOwnAlerts() {
        let session = makeSession(launching: .claude)
        defer { session.terminate() }
        func blockSubagent() {
            session.subagentTracker.apply([.updated(.waitingInput(id: "sub"))], origin: .liveLog)
        }

        inspect(session, finds: .claude, pid: firstPID)
        blockSubagent()
        blockSubagent()
        #expect(presenter.notifications.count == 1)

        let clearsBefore = presenter.clearCount
        inspect(session, finds: .claude, pid: secondPID)
        #expect(presenter.clearCount == clearsBefore + 1)
        blockSubagent()
        #expect(presenter.notifications.count == 2)
    }
}

@Suite("Agent Run State")
struct AgentRunStateTests {
    @Test("Resuming another conversation drops the old one, and finding its transcript settles the request")
    func resumeLifecycle() {
        var run = AgentRun()
        run.attachTranscript(path: "/logs/first.jsonl", agentKind: .claude)
        #expect(run.sessionID == "first")
        #expect(!run.isResuming)

        run.awaitResumedTranscript()
        run.detachTranscript()
        #expect(run.isResuming)
        #expect(run.transcriptPath == nil)
        #expect(run.sessionID == nil)

        run.attachTranscript(path: "/logs/second.jsonl", agentKind: .claude)
        #expect(run.sessionID == "second")
        #expect(!run.isResuming)
    }

    @Test("A session ID given on the command line wins over the transcript's file name")
    func explicitSessionIDWins() {
        var run = AgentRun()
        let adopted = ["explicit", "explicit", ""].map { run.adoptSessionID($0) }
        #expect(adopted == [true, false, false])
        run.attachTranscript(path: "/logs/rollout.jsonl", agentKind: .pi)
        #expect(run.sessionID == "explicit")

        var agy = AgentRun()
        agy.attachTranscript(path: "/x/brain/conv-7/.system_generated/logs/transcript.jsonl", agentKind: .agy)
        #expect(agy.sessionID == "conv-7")
    }

    @Test("Transcript search waits after a miss unless forced, and never runs while suppressed")
    func transcriptSearchPacing() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var search = TranscriptSearch()
        #expect(search.canAttempt(at: start))

        search.recordMiss(at: start)
        #expect(!search.canAttempt(at: start.addingTimeInterval(1)))
        #expect(search.canAttempt(at: start.addingTimeInterval(TranscriptSearch.missCooldownSeconds)))

        search.force()
        #expect(search.canAttempt(at: start.addingTimeInterval(1)))
        search.recordMiss(at: start)
        #expect(!search.isForced)

        search.suppress(until: start.addingTimeInterval(10))
        search.force()
        #expect(!search.canAttempt(at: start.addingTimeInterval(9)))
        search.liftSuppression()
        #expect(search.canAttempt(at: start.addingTimeInterval(9)))
    }

    @Test("Repeated tab alerts are dropped briefly, but a richer alert may follow a bell")
    func tabAlertRepeats() {
        let start = ContinuousClock.now
        var ledger = AlertLedger()
        let bell = ledger.admitTabAlert(.waitingOrAttention, isBell: true, at: start)
        let richer = ledger.admitTabAlert(.waitingOrAttention, isBell: false, at: start)
        #expect(bell && richer)

        let repeated = ledger.admitTabAlert(.waitingOrAttention, isBell: false, at: start)
        let trailingBell = ledger.admitTabAlert(.waitingOrAttention, isBell: true, at: start)
        #expect(!repeated && !trailingBell)

        let otherCategory = ledger.admitTabAlert(.completed, isBell: false, at: start)
        let afterWindow = ledger.admitTabAlert(.completed, isBell: false, at: start.advanced(by: .seconds(2)))
        #expect(otherCategory && afterWindow)
    }

    @Test("A subagent's banner is withdrawn only once it neither waits nor has an unseen failure")
    func settledSubagents() {
        var ledger = AlertLedger()
        let announcements = ["a", "a"].map { ledger.announceWaitingSubagent($0) }
        #expect(announcements == [true, false])

        let settledWhileFailed = ledger.settleSubagents(waiting: [], failed: ["a"])
        #expect(settledWhileFailed.isEmpty)
        let announcedFailure = ledger.announceFailedSubagent("a")
        #expect(announcedFailure)

        let settled = ledger.settleSubagents(waiting: [], failed: [])
        #expect(settled == ["a"])
        let announcedAgain = ledger.announceWaitingSubagent("a")
        #expect(announcedAgain)
    }

    @Test("A Pi session goes by its own ID, not by the name of its log")
    func piSessionID() {
        var run = AgentRun()
        run.attachTranscript(path: "/s/--w--/2026-12-27T03-01-55-846Z_01a2b572-9805.jsonl", agentKind: .pi)
        #expect(run.sessionID == "01a2b572-9805")

        run = AgentRun()
        run.attachTranscript(path: "/s/my_notes.jsonl", agentKind: .pi)
        #expect(run.sessionID == "my_notes")
    }
}

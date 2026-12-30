import Foundation
import GhosttyTerminal
import Testing
@testable import MewtyCore

@Suite("Terminal Session")
@MainActor
struct TerminalSessionTests {
    @Test("Turning off transcripts stops following the log")
    func transcriptSettingIsLive() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let log1 = tempDir.appendingPathComponent("sess-1.jsonl")
        try "{}\n".write(to: log1, atomically: true, encoding: .utf8)

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }

        session.logFollower.follow(transcriptPath: log1.path, agentKind: .claude)
        #expect(session.logFollower.transcriptPath == PathUtils.canonicalPath(log1.path))

        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        session.syncTranscriptDiscoverySetting()
        #expect(session.logFollower.transcriptPath == nil)
    }

    @Test("Progress reported by a shell is not the status of an agent")
    func earlyProgressOfShell() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }

        // Early OSC 9;4 in `.shell` must NOT flip shell status to `.running` or `.waitingInput`
        session.terminalDidReportProgress(state: .indeterminate, percent: nil)
        #expect(session.agentKind == .shell)
        #expect(session.status == .idle)
    }

    @Test("The bell is ignored when unwanted and after the tab is closed")
    func bellIsGuarded() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update { $0.notifyWhenWaitingInput = false }
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"),
            settings: settings
        )
        let presenter = PresenterSpy()
        session.presenter = presenter

        // Bell with `notifyWhenWaitingInput == false` must NOT emit alerts
        session.terminalDidRingBell()
        #expect(presenter.notifications.isEmpty)

        // Bell after `terminate()` must be ignored even when `notifyWhenWaitingInput == true`
        settings.update { $0.notifyWhenWaitingInput = true }
        session.terminate()
        session.terminalDidRingBell()
        #expect(presenter.notifications.isEmpty)
    }

    @Test("Disabling Track Session Transcripts clears live subagent effects, preserves read-only history, keeps main terminal running, and ignores unrelated settings")
    func disablingTranscriptsClearsLiveSubagentEffectsAndReenablingDoesNotReplayAlerts() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let presenter = PresenterSpy()
        let store = TabStore(settings: settings, sessionPresenter: presenter) { profile in
            TerminalSession(
                profile: profile,
                settings: settings,
                presenter: presenter,
                isAppActiveProvider: { false }
            )
        }
        defer { store.terminateAll() }

        let tabA = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat")) as? TerminalSession)
        let tabB = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat")) as? TerminalSession)
        let logA = tempDir.appendingPathComponent("sess-a.jsonl")
        let launchLine = #"{"type":"assistant","timestamp":"2026-12-30T10:00:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"sub-live","name":"Agent","input":{"subagent_type":"Worker","description":"Audit","run_in_background":true}}]}}"#
        let promptLine = #"{"type":"user","uuid":"p1","timestamp":"2026-12-30T09:59:00Z","message":{"role":"user","content":"Audit the repo"}}"#
        try ([promptLine, launchLine].joined(separator: "\n") + "\n").write(to: logA, atomically: true, encoding: .utf8)

        let observed = ForegroundProbe.Result(
            inspection: ForegroundInspection(foregroundPID: getpid(), workingDirectory: nil, detectedAgent: .claude, agentPID: getpid(), foregroundProcess: nil),
            isWatchedAgentAlive: true,
            workingDirectory: nil,
            project: nil,
            discoveredTranscriptPath: logA.path,
            didAttemptTranscriptDiscovery: true
        )
        tabA.applyForegroundInspection(observed, triggeredByCommandFinished: false)
        for _ in 0 ..< 100 where tabA.subagents.isEmpty || tabA.promptHistory.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        tabA.subagentTracker.apply([.updated(.waitingInput(id: "sub-live", name: "Worker", activity: "Approve?"))], origin: .liveLog)
        // Select tabA's subagent and put tabB on a running terminal signal.
        _ = store.jumpToSubagent(tabID: tabA.id, subagentID: "sub-live")
        // Switch away to tabB so tabA's waiting subagent counts in attention.
        tabB.terminalDidReportProgress(state: .indeterminate, percent: nil)
        tabA.subagentTracker.apply([.updated(.started(id: "sub-run", name: "Runner"))], origin: .liveLog)
        #expect(store.isPreventingSleep == true)
        #expect(store.attentionCount == 1)
        #expect(store.shouldConfirmClosing(session: tabA, ignoreIdleAgents: true) == true)

        // Unrelated setting change (fontSize / theme) must NOT schedule log inspection on tabs without a transcript.
        tabB.inspections.cancel()
        settings.update { $0.fontSize = 16 }
        #expect(tabB.inspections.isPending == false)

        // Select subagent again so we verify turning off tracking clears selectedSubagent too.
        _ = store.jumpToSubagent(tabID: tabA.id, subagentID: "sub-live")
        #expect(store.selectedSubagentID == "sub-live")

        // Record observed state INSIDE onScopedChange to prove state commits BEFORE notifications/views sync!
        var observedAttentionInCallback: Int?
        var observedSelectedInCallback: String?
        store.onScopedChange = { _ in
            observedAttentionInCallback = store.attentionCount
            observedSelectedInCallback = store.selectedSubagentID
        }

        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        #expect(tabA.logFollower.transcriptPath == nil)
        #expect(!tabA.inspections.isPending)
        // Read-only history is preserved, while live states/attention/selection/close confirmation clear.
        #expect(tabA.promptHistory.count == 1)
        #expect(tabA.subagents.count == 2)
        #expect(tabA.subagents.allSatisfy { !$0.isActive && !$0.needsAttention })
        #expect(store.selectedSubagentID == nil)
        #expect(store.attentionCount == 0)
        #expect(observedAttentionInCallback == 0)
        #expect(observedSelectedInCallback == nil)
        #expect(store.shouldConfirmClosing(session: tabA, ignoreIdleAgents: true) == false)
        // tabB still has terminal OSC 9;4 running evidence -> stays running & keeps sleep prevention!
        #expect(tabB.status == .running)
        #expect(store.shouldConfirmClosing(session: tabB, ignoreIdleAgents: true) == true)
        #expect(store.isPreventingSleep == true)

        // Ending tabB's terminal work releases sleep prevention completely.
        tabB.terminalDidReportProgress(state: .remove, percent: nil)
        #expect(store.isPreventingSleep == false)

        // Re-enabling Track Session Transcripts recovers live subagent activity from disk WITHOUT re-sending old alerts.
        let notifCountBeforeReenable = presenter.notifications.count
        settings.update { $0.autoDiscoverTranscriptPrompts = true }
        #expect(tabA.logFollower.transcriptPath == nil)
        #expect(tabA.inspections.isPending)
        tabA.applyForegroundInspection(observed, triggeredByCommandFinished: false)
        for _ in 0 ..< 150 where !tabA.subagents.contains(where: { $0.id == "sub-live" && $0.isActive }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(tabA.subagents.contains(where: { $0.id == "sub-live" && $0.isActive }))
        #expect(presenter.notifications.count == notifCountBeforeReenable)
    }

    @Test("Single log batch containing prompts, subagents, status, and title emits onScopedChange once with affected tab ID")
    func singleLogBatchCoalescesIntoOneScopedChange() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings, isAppActiveProvider: { false })
        }
        defer { store.terminateAll() }

        let session = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat")) as? TerminalSession)
        var emittedScopes: [TabStoreChangeScope] = []
        store.onScopedChange = { emittedScopes.append($0) }

        // Previously this single batch fired 4 separate `onScopedChange` notifications!
        session.logFollower.receive(AgentLogBatch([
            .userPrompt(PromptHistoryEntry(id: "p1", text: "Fix coalescing")),
            .subagentUpsert(.started(id: "sub-1", name: "Explore", task: "Check batching")),
            .sessionStatus(.running),
            .sessionTitle("Fix batch coalescing"),
        ], origin: .liveLog))

        #expect(emittedScopes == [.tabMetadata(tabID: session.id)])
        #expect(session.promptHistory.count == 1)
        #expect(session.subagents.count == 1)
        #expect(session.status == .running)
        #expect(session.agentTitle == "Fix batch coalescing")
    }
}

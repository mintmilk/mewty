import Foundation
import GhosttyTerminal
import Testing
@testable import MewtyCore

/// Covers when a tab asks for the user, when it stops asking, and that every entry point agrees.
@Suite("Attention Lifecycle")
@MainActor
struct AttentionLifecycleTests {
    @MainActor
    private final class AppFocus {
        var isActive = true
    }

    private func makeStore() throws -> (store: TabStore, first: TerminalSession, second: TerminalSession) {
        let store = TabStore { profile in TerminalSession(profile: profile) }
        let profile = TabLaunchProfile(agentKind: .claude, command: "/bin/cat")
        let first = try #require(store.createTab(profile: profile) as? TerminalSession)
        let second = try #require(store.createTab(profile: profile) as? TerminalSession)
        return (store, first, second)
    }

    private func apply(_ updates: SubagentUpdate..., to tracker: SubagentTracker) {
        tracker.apply(updates.map { .updated($0) }, origin: .liveLog)
    }

    @Test("A selected tab behind another window still receives alerts without a Dock bounce")
    func selectedTabNeedsWindowFocus() {
        let presenter = PresenterSpy()
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .pi, command: "/bin/cat"),
            presenter: presenter, isAppActiveProvider: { true }
        )
        defer { session.terminate() }
        session.isTabSelected = true
        for focused in [false, true] {
            presenter.isTerminalWindowFocused = focused
            session.applyTelemetry(.running, from: .log)
            session.applyTelemetry(.idle(.completed), from: .log)
            #expect(session.hasUnreadNotification == !focused)
            #expect(session.attention.isViewedByUser == focused)
        }
        #expect(presenter.notifications.count == 1)
        #expect(presenter.notifications.first?.isViewingTargetTab == false)
        #expect(presenter.notifications.first?.bounceDock == false)
    }

    @Test("Reading a failed child refreshes once even when its parent is still waiting")
    func readUnderWaitingParent() throws {
        let (store, first, _) = try makeStore()
        defer { store.terminateAll() }
        first.applyTelemetry(.waitingInput, from: .log)
        store.acknowledgeTabRead(tabID: first.id)
        apply(.finished(id: "child", isError: true), to: first.subagentTracker)
        #expect(first.subagents.first?.hasUnseenError == true)
        var changes = 0
        store.onScopedChange = { _ in changes += 1 }
        store.acknowledgeTabRead(tabID: first.id)
        store.acknowledgeTabRead(tabID: first.id)
        #expect(changes == 1)
        #expect(first.subagents.first?.hasUnseenError == false)
        #expect(first.status == .waitingInput)
    }

    @Test("Cancelling after an unread completion clears both green dot and unread alert")
    func cancelClearsUnreadCompletion() {
        let bg = AttentionContext(
            isTabSelected: false, isAppActive: false,
            notifyWhenWaitingInput: true, notifyWhenCompleted: true
        )
        var machine = AgentSessionStateMachine(agentKind: .pi, status: .idle)
        _ = machine.applyTelemetry(.running, from: .log, context: bg)
        let done = machine.applyTelemetry(.idle(.completed), from: .log, context: bg)
        #expect(done.notificationTrigger == .completed(message: nil))
        #expect(machine.hasCompletedTurn)
        #expect(machine.hasUnreadNotification)

        let cancelled = machine.applyTelemetry(.idle(.cancelled), from: .log, context: bg)
        #expect(cancelled.changed)
        #expect(cancelled.shouldClearDeliveredNotification)
        #expect(!machine.hasCompletedTurn)
        #expect(!machine.hasUnreadNotification)
    }

    // MARK: - Subagent failures

    @Test("A subagent failure survives a repeated finish, clears when it runs again, and asks again if it fails again")
    func subagentErrorFollowsTheLatestRun() throws {
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        apply(.finished(id: "a", isError: true), to: tracker)
        #expect(tracker.nodes.first?.needsAttention == true)

        // The parent often reports the same completion again without repeating the error.
        apply(.finished(id: "a", isError: false), to: tracker)
        #expect(tracker.nodes.first?.isError == true)

        #expect(tracker.acknowledgeErrors() == true)
        #expect(tracker.acknowledgeErrors() == false)
        #expect(tracker.nodes.first?.isError == true)
        #expect(tracker.nodes.first?.needsAttention == false)

        apply(.started(id: "a"), to: tracker)
        #expect(tracker.nodes.first?.isError == false)

        apply(.finished(id: "a", isError: true), to: tracker)
        #expect(tracker.nodes.first?.needsAttention == true)

        apply(.started(id: "a"), .finished(id: "a"), to: tracker)
        #expect(tracker.nodes.first?.isError == false)
    }

    @Test("A directory scan does not revive a failed subagent for writes made before it finished, but a later write does")
    func directoryScanKeepsFailedSubagentFinished() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-sub-revive-\(UUID().uuidString)", isDirectory: true)
        let subDir = tempDir.appendingPathComponent("sess/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainLog = tempDir.appendingPathComponent("sess.jsonl")
        try "{}\n".write(to: mainLog, atomically: true, encoding: .utf8)
        let failedLog = subDir.appendingPathComponent("agent-failed.jsonl")
        try "{}\n".write(to: failedLog, atomically: true, encoding: .utf8)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }
        follower.follow(transcriptPath: mainLog.path, agentKind: .claude)
        try await waitUntil { tracker.nodes.contains { $0.id == "failed" } }

        func write(_ text: String, to url: URL, modifiedAt date: Date) throws {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        // Its last line reaches disk just after the finish; the sibling's file triggers the scan.
        let finishedAt = Date()
        apply(.finished(id: "failed", isError: true, timestamp: finishedAt), to: tracker)
        try write("{}\n", to: failedLog, modifiedAt: finishedAt.addingTimeInterval(0.05))
        try "{}\n".write(to: subDir.appendingPathComponent("agent-second.jsonl"), atomically: true, encoding: .utf8)
        try await waitUntil { tracker.nodes.contains { $0.id == "second" } }
        let afterScan = try #require(tracker.nodes.first { $0.id == "failed" })
        #expect(afterScan.isFinished)
        #expect(afterScan.isError)

        // Activity well after the finish means it was resumed.
        try write("{}\n", to: failedLog, modifiedAt: finishedAt.addingTimeInterval(60))
        try "{}\n".write(to: subDir.appendingPathComponent("agent-third.jsonl"), atomically: true, encoding: .utf8)
        try await waitUntil { tracker.nodes.contains { $0.id == "third" } }
        let resumed = try #require(tracker.nodes.first { $0.id == "failed" })
        #expect(resumed.isActive)
        #expect(!resumed.isError)
    }

    @Test("Viewing a tab with a failed subagent clears it from the Dock count and Inbox, which lists the failure until then")
    func viewingAcknowledgesFailedSubagent() throws {
        let (store, first, second) = try makeStore()
        defer { store.terminateAll() }
        apply(.finished(id: "a", isError: true), to: first.subagentTracker)
        #expect(store.attentionCount == 1)

        let rail = TabRailView(theme: ThemeManager.fallbackOneDark)
        rail.setInboxMode(true)
        rail.update(snapshots: store.snapshots)
        #expect(rail.visibleTabIDs.contains(first.id))
        #expect(rail.visibleSubagentIDs == ["a"])

        store.selectTab(id: first.id)
        store.selectTab(id: second.id)
        #expect(store.attentionCount == 0)
        #expect(first.subagents.first?.isError == true)
        rail.update(snapshots: store.snapshots)
        #expect(rail.visibleSubagentIDs.isEmpty)
    }

    @Test("Clicking the already active tab redraws when that acknowledges a failure")
    func reselectingActiveTabPublishesAcknowledgement() throws {
        let (store, _, second) = try makeStore()
        defer { store.terminateAll() }
        apply(.finished(id: "a", isError: true), to: second.subagentTracker)

        var scopes: [TabStoreChangeScope] = []
        store.onScopedChange = { scopes.append($0) }
        store.selectTab(id: second.id)
        #expect(scopes == [.activeSelection])
        store.selectTab(id: second.id)
        #expect(scopes == [.activeSelection])
    }

    @Test("Subagent alerts seen in the foreground are not announced after leaving, while new ones are")
    func seenSubagentAttentionIsNotAnnouncedLater() {
        let presenter = PresenterSpy()
        let focus = AppFocus()
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"),
            presenter: presenter,
            isAppActiveProvider: { focus.isActive }
        )
        defer { session.terminate() }
        session.isTabSelected = true

        apply(.finished(id: "failed", isError: true), .waitingInput(id: "waiting"), to: session.subagentTracker)
        #expect(presenter.notifications.isEmpty)

        focus.isActive = false
        apply(.activity(id: "other", activity: "Read"), to: session.subagentTracker)
        #expect(presenter.notifications.isEmpty)
        // Still blocked, so it keeps counting as attention even though it is not announced again.
        #expect(session.subagents.first { $0.id == "waiting" }?.needsAttention == true)

        apply(.finished(id: "other", isError: true), to: session.subagentTracker)
        #expect(presenter.notifications.count == 1)

        // Answered, then blocked again: that is a new request.
        apply(.started(id: "waiting"), to: session.subagentTracker)
        apply(.waitingInput(id: "waiting"), to: session.subagentTracker)
        #expect(presenter.notifications.count == 2)
    }

    // MARK: - One definition of attention

    @Test("Unread tabs counted by the Dock badge are reachable from ⌘⇧U and the palette's ! filter")
    func everyEntryPointAgreesOnUnreadTabs() throws {
        let (store, first, _) = try makeStore()
        defer { store.terminateAll() }
        first.terminalDidReportProgress(state: .indeterminate, percent: nil)
        first.terminalDidReportProgress(state: .remove, percent: nil)
        #expect(first.status == .idle)
        #expect(first.hasUnreadNotification)
        #expect(store.attentionCount == 1)

        let hits = QuickSwitcherSearchEngine.filter(
            items: QuickSwitcherSearchEngine.buildCatalog(snapshots: store.snapshots),
            query: "!"
        )
        #expect(hits.map(\.action) == [.selectTab(first.id)])

        let target = try #require(store.nextAttentionTarget())
        #expect(target == TabStore.AttentionTarget(tabID: first.id, subagentID: nil))
        store.selectTab(id: target.tabID)
        #expect(store.activeTabID == first.id)
        #expect(store.attentionCount == 0)
        #expect(store.nextAttentionTarget() == nil)
    }

    // MARK: - Status fusion

    private func report(_ signal: StatusSignal, note: String? = nil, to machine: inout AgentSessionStateMachine) -> AgentStatusTransitionOutcome {
        machine.applyTelemetry(
            signal,
            notification: note,
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
    }

    @Test("A waiting alert never reuses a completion message, but keeps the specific prompt it is already waiting on")
    func waitingMessageDescribesTheWait() {
        var machine = AgentSessionStateMachine(agentKind: .claude, status: .running)
        _ = machine.applyDesktopNotification(
            title: "Claude",
            body: "Task complete",
            summary: "Claude — Task complete",
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        #expect(machine.status == .idle)
        #expect(report(.waitingInput, to: &machine).notificationTrigger == .waitingInput(message: "Waiting for input"))

        _ = report(.waitingInput, note: "Approve edit?", to: &machine)
        _ = report(.waitingInput, to: &machine)
        #expect(machine.latestNotification == "Approve edit?")
    }

    @Test("Dismissing waiting clears old approval text and unread, while a genuine new completion message is not swallowed")
    func waitingDismissalVsNewCompletion() {
        let bg = AttentionContext(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)

        // 1. Waiting dismissed without a completion message clears note, unread, and withdraws main banner.
        var dismissed = AgentSessionStateMachine(agentKind: .claude, status: .running)
        _ = dismissed.applyTelemetry(.waitingInput, notification: "Approve rm -rf?", context: bg)
        #expect(dismissed.hasUnreadNotification == true)
        #expect(dismissed.latestNotification == "Approve rm -rf?")

        let dismissOutcome = dismissed.applyTelemetry(.idle(.cancelled), context: bg)
        #expect(dismissed.status == .idle)
        #expect(dismissed.latestNotification == nil)
        #expect(dismissed.hasUnreadNotification == false)
        #expect(dismissed.hasCompletedTurn == false)
        #expect(dismissOutcome.shouldClearDeliveredNotification == true)
        #expect(dismissOutcome.notificationTrigger == nil)

        // 2. Waiting -> genuine new desktop completion message is NOT swallowed by the earlier waiting unread.
        var completed = AgentSessionStateMachine(agentKind: .claude, status: .running)
        _ = completed.applyTelemetry(.waitingInput, notification: "Approve edit?", context: bg)
        #expect(completed.hasUnreadNotification == true)

        let completeOutcome = completed.applyDesktopNotification(
            title: "Claude",
            body: "Build finished",
            summary: "Claude — Build finished",
            context: bg
        )
        #expect(completed.status == .idle)
        #expect(completed.hasCompletedTurn == true)
        #expect(completed.latestNotification == "Claude — Build finished")
        #expect(completed.hasUnreadNotification == true)
        #expect(completeOutcome.notificationTrigger == .desktopNotification(title: "Claude", body: "Build finished"))

        // 3. Replayed completion restores `hasCompletedTurn` silently without unread or alerts.
        var replayed = AgentSessionStateMachine(agentKind: .claude, status: .idle)
        let replayOutcome = replayed.applyTelemetry(.idle(.replayed(completed: true)), from: .log, context: bg)
        #expect(replayOutcome.changed == true)
        #expect(replayOutcome.notificationTrigger == nil)
        #expect(replayed.hasCompletedTurn == true)
        #expect(replayed.hasUnreadNotification == false)
    }

    @Test("OSC 9;4 remove only ends progress it owns and leaves other signals' status alone")
    func unownedProgressRemoveIsIgnored() {
        var machine = AgentSessionStateMachine(agentKind: .claude, status: .running)
        _ = report(.waitingInput, note: "Approve edit?", to: &machine)

        func progress(_ state: TerminalProgressState) -> AgentStatusTransitionOutcome {
            machine.applyProgressReport(
                state: state,
                context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
            )
        }

        #expect(progress(.remove) == .noChange)
        #expect(machine.status == .waitingInput)
        #expect(machine.latestNotification == "Approve edit?")

        _ = progress(.indeterminate)
        #expect(machine.status == .running)
        _ = progress(.remove)
        #expect(machine.status == .idle)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for the condition")
    }
}

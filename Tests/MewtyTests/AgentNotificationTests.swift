import AppKit
import Foundation
import Testing
@testable import MewtyCore

@MainActor
private final class MockNotificationBackend: AgentNotificationBackend {
    var isAvailable: Bool
    var authState: NotificationAuthorizationState
    var authStateAfterRequest: NotificationAuthorizationState
    var postShouldSucceed: Bool = true

    var postedNotifications: [RenderedUserNotification] = []
    var removedIdentifierBatches: [[String]] = []
    var fallbackBeepCount = 0
    var dockAttentionCount = 0
    var dockBadgeHistory: [String?] = []
    var openSettingsCount = 0
    var requestAuthorizationCount = 0

    var installedOnSelectTarget: (@MainActor (UUID, String?) -> Void)?

    init(
        isAvailable: Bool = true,
        authState: NotificationAuthorizationState = .authorized,
        authStateAfterRequest: NotificationAuthorizationState = .authorized
    ) {
        self.isAvailable = isAvailable
        self.authState = authState
        self.authStateAfterRequest = authStateAfterRequest
    }

    func installDelegate(
        activeTabIDProvider _: @escaping @MainActor () -> UUID?,
        isAppActiveProvider _: @escaping @MainActor () -> Bool,
        onSelectTarget: @escaping @MainActor (UUID, String?) -> Void
    ) {
        installedOnSelectTarget = onSelectTarget
    }

    var authGate: CheckedContinuation<Void, Never>?
    var suspendAuth = false
    var suspendPost = false
    var postContinuations: [(notification: RenderedUserNotification, continuation: CheckedContinuation<Bool, Never>)] = []
    var activeDeliveredByIdentifier: [String: RenderedUserNotification] = [:]

    func fetchAuthorizationState() async -> NotificationAuthorizationState {
        isAvailable ? authState : .unavailable
    }

    func requestAuthorization() async -> NotificationAuthorizationState {
        requestAuthorizationCount += 1
        if suspendAuth {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                authGate = continuation
            }
        } else {
            await Task.yield()
        }
        authState = authStateAfterRequest
        return isAvailable ? authState : .unavailable
    }

    func post(_ notification: RenderedUserNotification) async -> Bool {
        if suspendPost {
            let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                postContinuations.append((notification, continuation))
            }
            if result {
                postedNotifications.append(notification)
                activeDeliveredByIdentifier[notification.identifier] = notification
            }
            return result
        }
        postedNotifications.append(notification)
        if postShouldSucceed {
            activeDeliveredByIdentifier[notification.identifier] = notification
        }
        return postShouldSucceed
    }

    func removeDeliveredAndPending(identifiers: [String]) {
        removedIdentifierBatches.append(identifiers)
        for id in identifiers {
            activeDeliveredByIdentifier.removeValue(forKey: id)
        }
    }

    func playFallbackBeep() {
        fallbackBeepCount += 1
    }

    func requestDockAttention() {
        dockAttentionCount += 1
    }

    func setDockBadgeLabel(_ label: String?) {
        dockBadgeHistory.append(label)
    }

    func openSystemNotificationSettings() {
        openSettingsCount += 1
    }
}

@Suite("Agent Notifications, Dock Badge & Click-to-Jump")
struct AgentNotificationTests {
    @Test("AgentNotificationCenter renders clean per-tab titles, subtitles, bodies, and stable identifiers")
    @MainActor
    func rendersNotificationPayloadsCleanly() {
        let tabID = UUID()

        let waiting = AgentNotificationCenter.render(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "mewty",
            agentKind: .claude,
            trigger: .waitingInput(message: "  Approve   bash command?\n"),
            isAppActive: false,
            playSound: true,
            bounceDock: true
        ))
        #expect(waiting.identifier == "dev.mewty.tab.\(tabID.uuidString)")
        #expect(waiting.threadIdentifier == tabID.uuidString)
        #expect(waiting.title == "mewty")
        #expect(waiting.subtitle == "Claude Code · Needs attention")
        #expect(waiting.body == "Approve bash command?")
        #expect(waiting.playSound == true)
        #expect(waiting.tabID == tabID)
        #expect(waiting.subagentID == nil)

        let completed = AgentNotificationCenter.render(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "api-server",
            agentKind: .pi,
            trigger: .completed(message: nil),
            isAppActive: false,
            playSound: false,
            bounceDock: false
        ))
        #expect(completed.subtitle == "Pi · Task finished")
        #expect(completed.body == "Ready for your next prompt.")
        #expect(completed.playSound == false)

        let subagent = AgentNotificationCenter.render(AgentNotificationPayload(
            tabID: tabID,
            subagentID: "sub-42",
            tabTitle: "mewty",
            agentKind: .claude,
            trigger: .subagentWaitingInput(subagentID: "sub-42", subagentName: "Explore", message: "Needs confirmation"),
            isAppActive: false,
            playSound: true,
            bounceDock: true
        ))
        #expect(subagent.identifier == "dev.mewty.tab.\(tabID.uuidString).subagent.sub-42")
        #expect(subagent.subtitle == "Claude Code · Explore needs attention")
        #expect(subagent.body == "Needs confirmation")
        #expect(subagent.subagentID == "sub-42")

        let subagentErr = AgentNotificationCenter.render(AgentNotificationPayload(
            tabID: tabID,
            subagentID: "sub-err",
            tabTitle: "mewty",
            agentKind: .claude,
            trigger: .subagentError(subagentID: "sub-err", subagentName: "Runner", message: "Build failed"),
            isAppActive: false,
            playSound: true,
            bounceDock: true
        ))
        #expect(subagentErr.identifier == "dev.mewty.tab.\(tabID.uuidString).subagent.sub-err")
        #expect(subagentErr.subtitle == "Claude Code · Runner failed")
        #expect(subagentErr.body == "Build failed")

        let osc = AgentNotificationCenter.render(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "mewty",
            agentKind: .agy,
            trigger: .desktopNotification(title: "Build Check", body: "Tests passed"),
            isAppActive: false,
            playSound: true,
            bounceDock: false
        ))
        #expect(osc.subtitle == "Build Check")
        #expect(osc.body == "Tests passed")
    }

    @Test("AgentNotificationCenter avoids double-beeping when banners succeed, falls back when denied/unavailable, and manages Dock badge")
    @MainActor
    func deliverySoundFallbackAndDockBadge() async throws {
        let tabID = UUID()

        // 1. Authorized macOS banners: posts banner + Dock bounce, ZERO fallback beep (banner plays sound).
        let authorizedBackend = MockNotificationBackend(isAvailable: true, authState: .authorized)
        let center = AgentNotificationCenter(backend: authorizedBackend)
        center.deliver(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "mewty",
            agentKind: .claude,
            trigger: .waitingInput(message: "Approve edit?"),
            isAppActive: false,
            playSound: true,
            bounceDock: true
        ))
        for _ in 0 ..< 150 {
            if authorizedBackend.postedNotifications.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(authorizedBackend.postedNotifications.count == 1)
        #expect(authorizedBackend.postedNotifications.first?.playSound == true)
        #expect(authorizedBackend.dockAttentionCount == 1)
        #expect(authorizedBackend.fallbackBeepCount == 0)

        // Foreground inactive tab completion: posts banner without bouncing Dock.
        center.deliver(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "mewty",
            agentKind: .pi,
            trigger: .completed(message: nil),
            isAppActive: true,
            playSound: true,
            bounceDock: false
        ))
        for _ in 0 ..< 150 {
            if authorizedBackend.postedNotifications.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(authorizedBackend.postedNotifications.count == 2)
        #expect(authorizedBackend.dockAttentionCount == 1)
        #expect(authorizedBackend.fallbackBeepCount == 0)

        // Clear delivered notifications for tab.
        center.clearNotifications(forTabID: tabID)
        #expect(authorizedBackend.removedIdentifierBatches.last == ["dev.mewty.tab.\(tabID.uuidString)"])

        // Test notification sends visible banner with `isTest == true`.
        let sentTest = await center.sendTestNotification(playSound: true)
        #expect(sentTest == true)
        #expect(authorizedBackend.postedNotifications.last?.isTest == true)

        // Dock badge sync & toggle off.
        center.syncDockBadge(attentionCount: 2, enabled: true)
        #expect(center.lastDockBadgeLabel == "2")
        #expect(authorizedBackend.dockBadgeHistory.last == "2")
        center.syncDockBadge(attentionCount: 2, enabled: false)
        #expect(center.lastDockBadgeLabel == nil)
        #expect(authorizedBackend.dockBadgeHistory.last == Optional<String>.none)

        // 2. Denied macOS banners: falls back to single beep in background when playSound == true, silent when false.
        let deniedBackend = MockNotificationBackend(isAvailable: true, authState: .denied)
        let deniedCenter = AgentNotificationCenter(backend: deniedBackend)
        deniedCenter.deliver(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "mewty",
            agentKind: .claude,
            trigger: .waitingInput(message: "Approve?"),
            isAppActive: false,
            playSound: true,
            bounceDock: true
        ))
        for _ in 0 ..< 150 {
            if deniedBackend.fallbackBeepCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(deniedBackend.postedNotifications.isEmpty)
        #expect(deniedBackend.dockAttentionCount == 1)
        #expect(deniedBackend.fallbackBeepCount == 1)

        deniedCenter.deliver(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "mewty",
            agentKind: .claude,
            trigger: .waitingInput(message: "Silent"),
            isAppActive: false,
            playSound: false,
            bounceDock: true
        ))
        for _ in 0 ..< 150 {
            if deniedBackend.dockAttentionCount >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(deniedCenter.authorizationState == .denied)
        #expect(deniedBackend.fallbackBeepCount == 1)
        #expect(deniedBackend.dockAttentionCount == 2)
    }

    @Test("AgentSessionStateMachine emits completion & intervention triggers only when unfocused, suppresses badge when completion alerts off, and avoids OSC duplication")
    func stateMachineNotificationTriggers() {
        var sm = AgentSessionStateMachine(agentKind: .claude, status: .idle)

        // Focused active tab never emits notifications.
        let focusedRunning = sm.applyTelemetry(
            .running,
            context: .init(isTabSelected: true, isAppActive: true, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        #expect(focusedRunning.shouldClearDeliveredNotification == true)
        #expect(focusedRunning.notificationTrigger == nil)

        let focusedWaiting = sm.applyTelemetry(
            .waitingInput,
            notification: "Approve?",
            context: .init(isTabSelected: true, isAppActive: true, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        #expect(focusedWaiting.notificationTrigger == nil)
        #expect(focusedWaiting.shouldRequestUserAttention == false)

        // Background tab (app active, tab inactive) emits waitingInput without Dock bounce.
        _ = sm.applyTelemetry(
            .running,
            context: .init(isTabSelected: false, isAppActive: true, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        let bgTabWaiting = sm.applyTelemetry(
            .waitingInput,
            notification: "Allow write?",
            context: .init(isTabSelected: false, isAppActive: true, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        #expect(bgTabWaiting.notificationTrigger == .waitingInput(message: "Allow write?"))
        #expect(bgTabWaiting.shouldRequestUserAttention == false)

        // Running -> Idle while unfocused with `notifyWhenCompleted == true` emits `.completed`.
        _ = sm.applyTelemetry(
            .running,
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        let bgCompleted = sm.applyTelemetry(
            .idle(.completed),
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        #expect(bgCompleted.notificationTrigger == .completed(message: nil))
        #expect(bgCompleted.shouldRequestUserAttention == false)
        #expect(sm.hasUnreadNotification == true)

        // Idle -> Idle does NOT emit `.completed`, and a duplicate OSC 9 "Done" while already idle does NOT re-emit!
        let idleAgain = sm.applyTelemetry(
            .idle(.completed),
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        #expect(idleAgain.notificationTrigger == nil)

        let dupOSC = sm.applyDesktopNotification(
            title: "Claude",
            body: "Task completed",
            summary: "Claude — Task completed",
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: true)
        )
        #expect(dupOSC.notificationTrigger == nil)

        // Running -> Idle with `notifyWhenCompleted == false` suppresses BOTH `.completed` AND unread badge!
        _ = sm.applyTelemetry(
            .running,
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: false)
        )
        let mutedCompleted = sm.applyTelemetry(
            .idle(.completed),
            context: .init(isTabSelected: false, isAppActive: false, notifyWhenWaitingInput: true, notifyWhenCompleted: false)
        )
        #expect(mutedCompleted.notificationTrigger == nil)
        #expect(sm.hasUnreadNotification == false)
    }

    @Test("Delayed notification backend proves race-free auth wait, mid-post clear/close, same-slot replacement, and isolated main/subagent scopes")
    @MainActor
    func delayedBackendRaceConditionsAndSlotScopes() async throws {
        let tabID = UUID()
        let mainID = AgentNotificationCenter.notificationIdentifier(forTabID: tabID)
        let sub1ID = AgentNotificationCenter.notificationIdentifier(forTabID: tabID, subagentID: "sub-1")
        let sub2ID = AgentNotificationCenter.notificationIdentifier(forTabID: tabID, subagentID: "sub-2")

        // 1. Clearing during suspended authorization cancels delivery before `post`, sound, or Dock bounce.
        let authBackend = MockNotificationBackend(isAvailable: true, authState: .notDetermined, authStateAfterRequest: .authorized)
        authBackend.suspendAuth = true
        let authCenter = AgentNotificationCenter(backend: authBackend)
        authCenter.deliver(AgentNotificationPayload(
            tabID: tabID, tabTitle: "t", agentKind: .claude,
            trigger: .waitingInput(message: "Approve?"),
            isAppActive: false, isTabSelected: false, playSound: true, bounceDock: true
        ))
        for _ in 0 ..< 50 where authBackend.authGate == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(authBackend.authGate != nil)
        authCenter.clearMainTabNotification(forTabID: tabID)
        authBackend.authGate?.resume()
        authBackend.authGate = nil
        try await Task.sleep(for: .milliseconds(30))
        #expect(authBackend.postedNotifications.isEmpty)
        #expect(authBackend.dockAttentionCount == 0)
        #expect(authBackend.fallbackBeepCount == 0)

        // 2. Same-slot replacement while N1 is suspended inside `backend.post`:
        //    N1 must NOT withdraw N2, and N2 must be the final delivered notification in that slot!
        let postBackend = MockNotificationBackend(isAvailable: true, authState: .authorized)
        postBackend.suspendPost = true
        let postCenter = AgentNotificationCenter(backend: postBackend)
        postCenter.deliver(AgentNotificationPayload(
            tabID: tabID, tabTitle: "t", agentKind: .claude,
            trigger: .waitingInput(message: "First approval"),
            isAppActive: false, isTabSelected: false, playSound: false, bounceDock: false
        ))
        for _ in 0 ..< 50 where postBackend.postContinuations.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(postBackend.postContinuations.count == 1)

        // Queue N2 on the SAME main slot while N1 is still suspended inside `post`.
        postCenter.deliver(AgentNotificationPayload(
            tabID: tabID, tabTitle: "t", agentKind: .claude,
            trigger: .completed(message: "Second finished"),
            isAppActive: false, isTabSelected: false, playSound: false, bounceDock: false
        ))
        try await Task.sleep(for: .milliseconds(20))
        // Because the slot serializes posts, N2 waits for N1 to unwind before posting.
        #expect(postBackend.postContinuations.count == 1)

        // Complete N1 -> must NOT call removeDeliveredAndPending (it was superseded, not cleared).
        let first = postBackend.postContinuations.removeFirst()
        first.continuation.resume(returning: true)
        for _ in 0 ..< 50 where postBackend.postContinuations.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(postBackend.removedIdentifierBatches.isEmpty)
        let second = postBackend.postContinuations.removeFirst()
        #expect(second.notification.body == "Second finished")
        second.continuation.resume(returning: true)
        try await Task.sleep(for: .milliseconds(20))
        #expect(postBackend.activeDeliveredByIdentifier[mainID]?.body == "Second finished")

        // 3. Tab close while a post is mid-flight withdraws the late-landing banner cleanly.
        postCenter.deliver(AgentNotificationPayload(
            tabID: tabID, subagentID: "sub-1", tabTitle: "t", agentKind: .claude,
            trigger: .subagentWaitingInput(subagentID: "sub-1", subagentName: "Rev", message: "Approve?"),
            isAppActive: false, isTabSelected: false, playSound: false, bounceDock: false
        ))
        for _ in 0 ..< 50 where postBackend.postContinuations.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        postCenter.tabDidClose(tabID: tabID)
        let lateSub = postBackend.postContinuations.removeFirst()
        lateSub.continuation.resume(returning: true)
        try await Task.sleep(for: .milliseconds(20))
        #expect(postBackend.activeDeliveredByIdentifier[sub1ID] == nil)
        #expect(postBackend.activeDeliveredByIdentifier[mainID] == nil)

        // 4. Separate withdrawal scopes: clearing main leaves subagents; clearing sub-1 leaves main & sub-2.
        postBackend.suspendPost = false
        postCenter.deliver(AgentNotificationPayload(
            tabID: tabID, tabTitle: "t", agentKind: .claude,
            trigger: .waitingInput(message: "Main"),
            isAppActive: false, isTabSelected: false, playSound: false, bounceDock: false
        ))
        postCenter.deliver(AgentNotificationPayload(
            tabID: tabID, subagentID: "sub-1", tabTitle: "t", agentKind: .claude,
            trigger: .subagentWaitingInput(subagentID: "sub-1", subagentName: "S1", message: "Sub 1"),
            isAppActive: false, isTabSelected: false, playSound: false, bounceDock: false
        ))
        postCenter.deliver(AgentNotificationPayload(
            tabID: tabID, subagentID: "sub-2", tabTitle: "t", agentKind: .claude,
            trigger: .subagentWaitingInput(subagentID: "sub-2", subagentName: "S2", message: "Sub 2"),
            isAppActive: false, isTabSelected: false, playSound: false, bounceDock: false
        ))
        for _ in 0 ..< 50 where postBackend.activeDeliveredByIdentifier.count < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        postCenter.clearMainTabNotification(forTabID: tabID)
        #expect(postBackend.activeDeliveredByIdentifier[mainID] == nil)
        #expect(postBackend.activeDeliveredByIdentifier[sub1ID] != nil)
        #expect(postBackend.activeDeliveredByIdentifier[sub2ID] != nil)

        postCenter.clearNotification(forTabID: tabID, subagentID: "sub-1")
        #expect(postBackend.activeDeliveredByIdentifier[sub1ID] == nil)
        #expect(postBackend.activeDeliveredByIdentifier[sub2ID] != nil)

        postCenter.clearNotifications(forTabID: tabID)
        #expect(postBackend.activeDeliveredByIdentifier.isEmpty)
    }

    @Test("Same log batch with waiting subagent and parent running delivers subagent alert without parent wiping it")
    @MainActor
    func sameBatchWaitingSubagentAndParentRunning() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let backend = MockNotificationBackend(isAvailable: true, authState: .authorized)
        let center = AgentNotificationCenter(backend: backend)
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings, isAppActiveProvider: { false })
        }
        let tab = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat")) as? TerminalSession)
        tab.isTabSelected = false
        let controller = MainWindowController(
            tabStore: store,
            runtime: .shared,
            themeManager: .shared,
            settings: settings,
            notificationCenter: center
        )
        defer { controller.window?.close() }

        // Put parent into waitingInput first so parent `.running` actually triggers main-slot withdrawal.
        tab.applyScreenSignal(.waitingInput)
        for _ in 0 ..< 50 where backend.postedNotifications.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(backend.activeDeliveredByIdentifier.count == 1)

        // Single batch: subagent needs approval + parent continues running!
        tab.logFollower.receive(AgentLogBatch([
            .subagentUpsert(.waitingInput(id: "rev", name: "Reviewer", activity: "Approve patch")),
            .sessionStatus(.running),
        ], origin: .liveLog))
        // Repeated parent running afterwards must NOT wipe Reviewer's alert either!
        tab.logFollower.receive(AgentLogBatch([.sessionStatus(.running)], origin: .liveLog))

        let mainID = AgentNotificationCenter.notificationIdentifier(forTabID: tab.id)
        let subID = AgentNotificationCenter.notificationIdentifier(forTabID: tab.id, subagentID: "rev")
        for _ in 0 ..< 50 where backend.activeDeliveredByIdentifier[subID] == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(backend.activeDeliveredByIdentifier[mainID] == nil)
        #expect(backend.activeDeliveredByIdentifier[subID]?.body == "Approve patch")
    }

    @Test("AgentNotificationCenter cancels stale in-flight deliveries, coalesces authorization, and plays fallback sound for unfocused background tabs")
    @MainActor
    func notificationCancellationCoalescingAndSoundParity() async throws {
        let tabID = UUID()

        // 1. Clearing tab notifications cancels an in-flight delivery before it can post a stale banner.
        let backend = MockNotificationBackend(isAvailable: true, authState: .authorized)
        let center = AgentNotificationCenter(backend: backend)
        center.deliver(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "mewty",
            agentKind: .claude,
            trigger: .completed(message: nil),
            isAppActive: false,
            isTabSelected: false,
            playSound: true,
            bounceDock: false
        ))
        center.clearNotifications(forTabID: tabID)
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(center.authorizationState != .unavailable)
        #expect(backend.postedNotifications.isEmpty)

        // 2. Concurrent deliveries in `.notDetermined` coalesce into ONE authorization prompt
        //    and BOTH await its outcome so neither banner is dropped.
        let notDetBackend = MockNotificationBackend(isAvailable: true, authState: .notDetermined, authStateAfterRequest: .authorized)
        let notDetCenter = AgentNotificationCenter(backend: notDetBackend)
        notDetCenter.deliver(AgentNotificationPayload(
            tabID: UUID(),
            tabTitle: "t1",
            agentKind: .claude,
            trigger: .completed(message: nil),
            isAppActive: false,
            isTabSelected: false,
            playSound: false,
            bounceDock: false
        ))
        notDetCenter.deliver(AgentNotificationPayload(
            tabID: UUID(),
            tabTitle: "t2",
            agentKind: .pi,
            trigger: .completed(message: nil),
            isAppActive: false,
            isTabSelected: false,
            playSound: false,
            bounceDock: false
        ))
        for _ in 0 ..< 150 {
            if notDetBackend.postedNotifications.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(notDetCenter.authorizationState == .authorized)
        #expect(notDetBackend.requestAuthorizationCount == 1)
        #expect(notDetBackend.postedNotifications.count == 2)

        // 3. Denied fallback plays sound for unfocused background tab even when app is active (matching banner parity).
        let deniedBackend = MockNotificationBackend(isAvailable: true, authState: .denied)
        let deniedCenter = AgentNotificationCenter(backend: deniedBackend)
        deniedCenter.deliver(AgentNotificationPayload(
            tabID: tabID,
            tabTitle: "bg-tab",
            agentKind: .pi,
            trigger: .completed(message: nil),
            isAppActive: true,
            isTabSelected: false,
            playSound: true,
            bounceDock: false
        ))
        for _ in 0 ..< 150 {
            if deniedBackend.fallbackBeepCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(deniedCenter.authorizationState == .denied)
        #expect(deniedBackend.fallbackBeepCount == 1)
    }

    @Test("MainWindowController syncs Dock badge, alerts on subagent errors, expands collapsed trees on click, and clears delivered banners")
    @MainActor
    func mainWindowNotificationNavigationAndDockBadge() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-notif-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let backend = MockNotificationBackend(isAvailable: true, authState: .authorized)
        let notificationCenter = AgentNotificationCenter(backend: backend)

        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings)
        }
        let tabA = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat")) as? TerminalSession)
        let tabB = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .pi, command: "/bin/cat")) as? TerminalSession)
        #expect(store.activeTabID == tabB.id)

        let controller = MainWindowController(
            tabStore: store,
            runtime: .shared,
            themeManager: .shared,
            settings: settings,
            notificationCenter: notificationCenter
        )
        defer { controller.window?.close() }

        // Background tabA finishes a running turn via pure read-only OSC 9;4 telemetry -> posts completion banner + sets Dock badge "1".
        tabA.terminalDidReportProgress(state: .indeterminate, percent: nil)
        tabA.terminalDidReportProgress(state: .remove, percent: nil)
        // A trailing terminal bell right after completion must NOT overwrite the completion banner with `.bell`.
        tabA.terminalDidRingBell()
        try await Task.sleep(for: .milliseconds(50))

        #expect(backend.postedNotifications.contains { $0.tabID == tabA.id && $0.subtitle == "Claude Code · Task finished" })
        #expect(!backend.postedNotifications.contains { $0.tabID == tabA.id && $0.body == "Terminal requested your attention." })
        #expect(notificationCenter.lastDockBadgeLabel == "1")

        // Disabling `showDockBadge` clears badge immediately in place.
        settings.update { $0.showDockBadge = false }
        #expect(notificationCenter.lastDockBadgeLabel == nil)
        settings.update { $0.showDockBadge = true }
        #expect(notificationCenter.lastDockBadgeLabel == "1")

        // Subagent entering waitingInput & another reporting error on collapsed unfocused tabA both emit distinct subagent banners.
        tabA.setSubagentTreeExpanded(false, notify: false)
        tabA.subagentTracker.apply([
            .updated(.waitingInput(
                id: "sub-9",
                name: "Researcher",
                activity: "Approve command"
            )),
            .updated(.finished(
                id: "sub-err",
                name: "Builder",
                task: "Compile failed",
                isError: true
            )),
        ], origin: .liveLog)
        try await Task.sleep(for: .milliseconds(50))
        #expect(backend.postedNotifications.contains {
            $0.tabID == tabA.id && $0.subagentID == "sub-9" && $0.subtitle == "Claude Code · Researcher needs attention"
        })
        #expect(backend.postedNotifications.contains {
            $0.tabID == tabA.id && $0.subagentID == "sub-err" && $0.subtitle == "Claude Code · Builder failed"
        })

        // Clicking subagent notification expands collapsed tree, navigates to tabA, and clears main + subagent banners.
        controller.navigateToNotificationTarget(tabID: tabA.id, subagentID: "sub-9")
        #expect(store.activeTabID == tabA.id)
        #expect(tabA.isSubagentTreeExpanded == true)
        #expect(tabA.hasUnreadNotification == false)
        #expect(backend.removedIdentifierBatches.contains { $0.contains("dev.mewty.tab.\(tabA.id.uuidString)") })
        #expect(backend.removedIdentifierBatches.contains { $0.contains("dev.mewty.tab.\(tabA.id.uuidString).subagent.sub-9") })
    }

    @Test("MewtySettings persists new notification fields and Settings Agents reflects authorization states cleanly")
    @MainActor
    func settingsNotificationPersistenceAndPermissionUI() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-notif-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: configURL)
        #expect(settings.values.notifyWhenWaitingInput == true)
        #expect(settings.values.notifyWhenCompleted == true)
        #expect(settings.values.notificationSoundEnabled == true)
        #expect(settings.values.showDockBadge == true)

        settings.update {
            $0.notifyWhenCompleted = false
            $0.notificationSoundEnabled = false
            $0.showDockBadge = false
        }
        let reloaded = MewtySettings(configFileURL: configURL)
        #expect(reloaded.values.notifyWhenCompleted == false)
        #expect(reloaded.values.notificationSoundEnabled == false)
        #expect(reloaded.values.showDockBadge == false)

        // Verify Agents permission presentation across all authorization states.
        let allowed = AgentsSectionBinder.notificationPermissionPresentation(for: .authorized)
        #expect(allowed.badgeText == "Allowed")
        #expect(allowed.actionTitle == "Send Test")

        let notDetermined = AgentsSectionBinder.notificationPermissionPresentation(for: .notDetermined)
        #expect(notDetermined.badgeText == "Not Enabled")
        #expect(notDetermined.actionTitle == "Enable")

        let denied = AgentsSectionBinder.notificationPermissionPresentation(for: .denied)
        #expect(denied.badgeText == "Disabled")
        #expect(denied.actionTitle == "System Settings")

        let unavailable = AgentsSectionBinder.notificationPermissionPresentation(for: .unavailable)
        #expect(unavailable.badgeText == "App Bundle Required")
        #expect(unavailable.actionTitle == nil)
    }

    @Test("Viewed tab excludes minimized, unfocused, and command-palette states while notification click switches without clearing the old tab")
    @MainActor
    func viewedTabVisibilityAcrossWindowStatesAndNotificationClick() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let backend = MockNotificationBackend(isAvailable: true, authState: .authorized)
        let center = AgentNotificationCenter(backend: backend)
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings, isAppActiveProvider: { true })
        }
        let tabA = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .pi, command: "/bin/cat")) as? TerminalSession)
        let tabB = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .pi, command: "/bin/cat")) as? TerminalSession)
        store.selectTab(id: tabA.id)

        let controller = MainWindowController(
            tabStore: store,
            runtime: .shared,
            themeManager: .shared,
            settings: settings,
            notificationCenter: center
        )
        defer { controller.window?.close() }

        center.configure(
            activeTabIDProvider: { [weak controller] in controller?.viewedTabID },
            isAppActiveProvider: { true },
            onSelectTarget: { [weak controller] tabID, subagentID in
                controller?.navigateToNotificationTarget(tabID: tabID, subagentID: subagentID)
            }
        )

        // 1. Main window not focused (e.g. minimized or behind Settings): selected tabA is NOT viewed.
        #expect(controller.viewedTabID == nil)
        tabA.applyTelemetry(.running, from: .log)
        tabA.applyTelemetry(.idle(.completed), from: .log)
        #expect(tabA.hasUnreadNotification == true)
        #expect(center.lastDockBadgeLabel == "1")
        for _ in 0 ..< 50 where backend.postedNotifications.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(backend.postedNotifications.contains { $0.tabID == tabA.id })
        #expect(backend.dockAttentionCount == 0)

        // 2. Command Palette open: active tab is never considered viewed, and Dock badge stays synced.
        controller.toggleCommandPalette(nil)
        #expect(controller.quickSwitcher?.isVisible == true)
        #expect(!controller.isTerminalWindowFocused)
        #expect(controller.viewedTabID == nil)
        #expect(center.lastDockBadgeLabel == "1")
        controller.quickSwitcher?.dismiss(restoreParentFocus: true)
        #expect(controller.quickSwitcher?.isVisible != true)

        // 3. Background tabB completes while tabA is still unread and selected; clicking tabB's
        //    notification navigates to tabB and clears tabB WITHOUT clearing tabA's unread state.
        tabB.applyTelemetry(.running, from: .log)
        tabB.applyTelemetry(.idle(.completed), from: .log)
        #expect(tabB.hasUnreadNotification == true)
        #expect(center.lastDockBadgeLabel == "2")
        for _ in 0 ..< 50 where !backend.postedNotifications.contains(where: { $0.tabID == tabB.id }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        backend.installedOnSelectTarget?(tabB.id, nil)
        #expect(store.activeTabID == tabB.id)
        #expect(tabB.hasUnreadNotification == false)
        #expect(tabA.hasUnreadNotification == true)
        #expect(center.lastDockBadgeLabel == "1")
        #expect(backend.removedIdentifierBatches.contains { $0.contains(AgentNotificationCenter.notificationIdentifier(forTabID: tabB.id)) })
    }
}

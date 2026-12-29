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

    func fetchAuthorizationState() async -> NotificationAuthorizationState {
        isAvailable ? authState : .unavailable
    }

    func requestAuthorization() async -> NotificationAuthorizationState {
        requestAuthorizationCount += 1
        await Task.yield()
        authState = authStateAfterRequest
        return isAvailable ? authState : .unavailable
    }

    func post(_ notification: RenderedUserNotification) async -> Bool {
        postedNotifications.append(notification)
        return postShouldSucceed
    }

    func removeDeliveredAndPending(identifiers: [String]) {
        removedIdentifierBatches.append(identifiers)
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
            agentKind: .codex,
            trigger: .completed(message: nil),
            isAppActive: false,
            playSound: false,
            bounceDock: false
        ))
        #expect(completed.subtitle == "Codex · Task finished")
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
            agentKind: .codex,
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
        let focusedRunning = sm.applyTelemetryStatus(
            .running,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        #expect(focusedRunning.shouldClearDeliveredNotification == true)
        #expect(focusedRunning.notificationTrigger == nil)

        let focusedWaiting = sm.applyTelemetryStatus(
            .waitingInput,
            notification: "Approve?",
            markUnreadWhenUnfocused: true,
            isTabSelected: true,
            isAppActive: true,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        #expect(focusedWaiting.notificationTrigger == nil)
        #expect(focusedWaiting.shouldRequestUserAttention == false)

        // Background tab (app active, tab inactive) emits waitingInput without Dock bounce.
        _ = sm.applyTelemetryStatus(
            .running,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        let bgTabWaiting = sm.applyTelemetryStatus(
            .waitingInput,
            notification: "Allow write?",
            markUnreadWhenUnfocused: true,
            isTabSelected: false,
            isAppActive: true,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        #expect(bgTabWaiting.notificationTrigger == .waitingInput(message: "Allow write?"))
        #expect(bgTabWaiting.shouldRequestUserAttention == false)

        // Running -> Idle while unfocused with `notifyWhenCompleted == true` emits `.completed`.
        _ = sm.applyTelemetryStatus(
            .running,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: false,
            isAppActive: false,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        let bgCompleted = sm.applyTelemetryStatus(
            .idle,
            notification: nil,
            markUnreadWhenUnfocused: true,
            isTabSelected: false,
            isAppActive: false,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        #expect(bgCompleted.notificationTrigger == .completed(message: nil))
        #expect(bgCompleted.shouldRequestUserAttention == false)
        #expect(sm.hasUnreadNotification == true)

        // Idle -> Idle does NOT emit `.completed`, and a duplicate OSC 9 "Done" while already idle does NOT re-emit!
        let idleAgain = sm.applyTelemetryStatus(
            .idle,
            notification: nil,
            markUnreadWhenUnfocused: true,
            isTabSelected: false,
            isAppActive: false,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        #expect(idleAgain.notificationTrigger == nil)

        let dupOSC = sm.applyDesktopNotification(
            title: "Claude",
            body: "Task completed",
            summary: "Claude — Task completed",
            hasTrackedAgent: true,
            isTabSelected: false,
            isAppActive: false,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: true
        )
        #expect(dupOSC.notificationTrigger == nil)

        // Running -> Idle with `notifyWhenCompleted == false` suppresses BOTH `.completed` AND unread badge!
        _ = sm.applyTelemetryStatus(
            .running,
            notification: nil,
            markUnreadWhenUnfocused: false,
            isTabSelected: false,
            isAppActive: false,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: false
        )
        let mutedCompleted = sm.applyTelemetryStatus(
            .idle,
            notification: nil,
            markUnreadWhenUnfocused: true,
            isTabSelected: false,
            isAppActive: false,
            notifyWhenWaitingInput: true,
            notifyWhenCompleted: false
        )
        #expect(mutedCompleted.notificationTrigger == nil)
        #expect(sm.hasUnreadNotification == false)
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
            agentKind: .codex,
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
            agentKind: .codex,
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
        let tabB = try #require(store.createTab(profile: TabLaunchProfile(agentKind: .codex, command: "/bin/cat")) as? TerminalSession)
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
        tabA.subagentTracker.applyLogEvents([
            .subagentUpsert(.waitingInput(
                id: "sub-9",
                name: "Researcher",
                activity: "Approve command"
            )),
            .subagentUpsert(.finished(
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
}

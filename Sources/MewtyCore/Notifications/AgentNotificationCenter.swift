import AppKit
import Foundation
import OSLog
import os
@preconcurrency import UserNotifications

private let notificationLogger = Logger(subsystem: "dev.mewty.terminal", category: "AgentNotificationCenter")

public extension Notification.Name {
    static let mewtyNotificationAuthorizationDidChange = Notification.Name("dev.mewty.notificationAuthorizationDidChange")
}

// MARK: - Notification Domain Models

/// Semantic event that triggered an agent user notification.
public enum AgentNotificationTrigger: Equatable, Sendable {
    case waitingInput(message: String)
    case completed(message: String?)
    case desktopNotification(title: String, body: String)
    case subagentWaitingInput(subagentID: String, subagentName: String, message: String)
    case subagentError(subagentID: String, subagentName: String, message: String)
    case bell
}

/// Complete notification payload emitted by a `TerminalSession` for delivery by the host UI.
public struct AgentNotificationPayload: Equatable, Sendable {
    public let tabID: UUID
    public let subagentID: String?
    public let tabTitle: String
    public let agentKind: AgentKind
    public let trigger: AgentNotificationTrigger
    public let isAppActive: Bool
    public let isTabSelected: Bool
    public let playSound: Bool
    public let bounceDock: Bool

    public var isViewingTargetTab: Bool {
        isAppActive && isTabSelected
    }

    public init(
        tabID: UUID,
        subagentID: String? = nil,
        tabTitle: String,
        agentKind: AgentKind,
        trigger: AgentNotificationTrigger,
        isAppActive: Bool,
        isTabSelected: Bool = false,
        playSound: Bool,
        bounceDock: Bool
    ) {
        self.tabID = tabID
        self.subagentID = subagentID
        self.tabTitle = tabTitle
        self.agentKind = agentKind
        self.trigger = trigger
        self.isAppActive = isAppActive
        self.isTabSelected = isTabSelected
        self.playSound = playSound
        self.bounceDock = bounceDock
    }
}

/// Normalized macOS UserNotifications authorization state (safe outside `.app` bundles).
public enum NotificationAuthorizationState: String, Equatable, Sendable {
    case authorized
    case provisional
    case denied
    case notDetermined
    case unavailable

    public var canDeliverSystemBanners: Bool {
        self == .authorized || self == .provisional
    }
}

/// Rendered notification content prepared for `UNUserNotificationCenter` (also asserted in unit tests).
public struct RenderedUserNotification: Equatable, Sendable {
    public let identifier: String
    public let threadIdentifier: String
    public let title: String
    public let subtitle: String
    public let body: String
    public let playSound: Bool
    public let tabID: UUID?
    public let subagentID: String?
    public let isTest: Bool
}

// MARK: - Testable System Delivery Backend Protocol

@MainActor
public protocol AgentNotificationBackend: AnyObject {
    var isAvailable: Bool { get }
    func installDelegate(
        activeTabIDProvider: @escaping @MainActor () -> UUID?,
        isAppActiveProvider: @escaping @MainActor () -> Bool,
        onSelectTarget: @escaping @MainActor (UUID, String?) -> Void
    )
    func fetchAuthorizationState() async -> NotificationAuthorizationState
    func requestAuthorization() async -> NotificationAuthorizationState
    func post(_ notification: RenderedUserNotification) async -> Bool
    func removeDeliveredAndPending(identifiers: [String])
    func playFallbackBeep()
    func requestDockAttention()
    func setDockBadgeLabel(_ label: String?)
    func openSystemNotificationSettings()
}

// MARK: - Native macOS UNUserNotificationCenter Backend

@MainActor
private final class SystemUserNotificationBackend: NSObject, AgentNotificationBackend {
    private final class DelegateBridge: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        private struct Handlers {
            var activeTabIDProvider: (@MainActor () -> UUID?)?
            var isAppActiveProvider: (@MainActor () -> Bool)?
            var onSelectTarget: (@MainActor (UUID, String?) -> Void)?
        }

        private let handlers = OSAllocatedUnfairLock(initialState: Handlers())

        func configure(
            activeTabIDProvider: @escaping @MainActor () -> UUID?,
            isAppActiveProvider: @escaping @MainActor () -> Bool,
            onSelectTarget: @escaping @MainActor (UUID, String?) -> Void
        ) {
            handlers.withLock { state in
                state.activeTabIDProvider = activeTabIDProvider
                state.isAppActiveProvider = isAppActiveProvider
                state.onSelectTarget = onSelectTarget
            }
        }

        func userNotificationCenter(
            _: UNUserNotificationCenter,
            willPresent notification: UNNotification
        ) async -> UNNotificationPresentationOptions {
            let userInfo = notification.request.content.userInfo
            let isTest = (userInfo[AgentNotificationCenter.isTestUserInfoKey] as? Bool) == true
            let playSound = (userInfo[AgentNotificationCenter.playSoundUserInfoKey] as? Bool) == true
            let targetTabString = userInfo[AgentNotificationCenter.tabIDUserInfoKey] as? String

            if isTest {
                return playSound ? [.banner, .list, .sound] : [.banner, .list]
            }

            let snapshot = handlers.withLock { ($0.isAppActiveProvider, $0.activeTabIDProvider) }
            let isViewingTargetTab = await MainActor.run { () -> Bool in
                guard snapshot.0?() == true,
                      let targetTabString,
                      let activeID = snapshot.1?()
                else { return false }
                return activeID.uuidString == targetTabString
            }

            if isViewingTargetTab {
                return []
            }
            return playSound ? [.banner, .list, .sound] : [.banner, .list]
        }

        func userNotificationCenter(
            _: UNUserNotificationCenter,
            didReceive response: UNNotificationResponse
        ) async {
            let userInfo = response.notification.request.content.userInfo
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
                  let tabIDString = userInfo[AgentNotificationCenter.tabIDUserInfoKey] as? String,
                  let tabID = UUID(uuidString: tabIDString)
            else { return }
            let subagentID = userInfo[AgentNotificationCenter.subagentIDUserInfoKey] as? String
            let onSelect = handlers.withLock(\.onSelectTarget)

            await MainActor.run {
                onSelect?(tabID, subagentID)
            }
        }
    }

    private let bridge = DelegateBridge()
    private var delegateInstalled = false

    /// Guard against macOS throwing `NSInternalInconsistencyException` when calling
    /// `UNUserNotificationCenter.current()` from an unbundled executable (`swift test` / CLI).
    var isAvailable: Bool {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension.lowercased() == "app" else { return false }
        guard let id = bundle.bundleIdentifier, !id.isEmpty else { return false }
        return true
    }

    func installDelegate(
        activeTabIDProvider: @escaping @MainActor () -> UUID?,
        isAppActiveProvider: @escaping @MainActor () -> Bool,
        onSelectTarget: @escaping @MainActor (UUID, String?) -> Void
    ) {
        bridge.configure(
            activeTabIDProvider: activeTabIDProvider,
            isAppActiveProvider: isAppActiveProvider,
            onSelectTarget: onSelectTarget
        )

        guard isAvailable, !delegateInstalled else { return }
        UNUserNotificationCenter.current().delegate = bridge
        delegateInstalled = true
    }

    func fetchAuthorizationState() async -> NotificationAuthorizationState {
        guard isAvailable else { return .unavailable }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.mapStatus(settings.authorizationStatus)
    }

    func requestAuthorization() async -> NotificationAuthorizationState {
        guard isAvailable else { return .unavailable }
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .sound, .badge]
            )
        } catch {
            notificationLogger.error(
                "Failed to request notification authorization: \(error.localizedDescription, privacy: .public)"
            )
        }
        return await fetchAuthorizationState()
    }

    func post(_ notification: RenderedUserNotification) async -> Bool {
        guard isAvailable else { return false }
        let content = UNMutableNotificationContent()
        content.title = notification.title
        if !notification.subtitle.isEmpty {
            content.subtitle = notification.subtitle
        }
        content.body = notification.body
        content.threadIdentifier = notification.threadIdentifier
        if notification.playSound {
            content.sound = .default
        }
        content.interruptionLevel = .active

        var userInfo: [AnyHashable: Any] = [
            AgentNotificationCenter.playSoundUserInfoKey: notification.playSound,
            AgentNotificationCenter.isTestUserInfoKey: notification.isTest,
        ]
        if let tabID = notification.tabID {
            userInfo[AgentNotificationCenter.tabIDUserInfoKey] = tabID.uuidString
        }
        if let subagentID = notification.subagentID {
            userInfo[AgentNotificationCenter.subagentIDUserInfoKey] = subagentID
        }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: notification.identifier,
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            notificationLogger.error(
                "Failed to deliver macOS notification \(notification.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    func removeDeliveredAndPending(identifiers: [String]) {
        guard isAvailable, !identifiers.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func playFallbackBeep() {
        NSSound.beep()
    }

    func requestDockAttention() {
        NSApp?.requestUserAttention(.informationalRequest)
    }

    func setDockBadgeLabel(_ label: String?) {
        NSApp?.dockTile.badgeLabel = label
    }

    func openSystemNotificationSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.notifications",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private static func mapStatus(_ status: UNAuthorizationStatus) -> NotificationAuthorizationState {
        switch status {
        case .authorized: .authorized
        case .provisional: .provisional
        case .denied: .denied
        case .notDetermined: .notDetermined
        @unknown default: .notDetermined
        }
    }
}

// MARK: - AgentNotificationCenter

/// Unified macOS notification coordinator managing:
/// - Native `UNUserNotificationCenter` banners with per-tab & per-subagent identifiers
/// - Async generation cancellation tokens (superseding older posts & cancelling on view/close)
/// - Coalesced authorization requests & cached permission state
/// - Live Dock icon attention badge (`NSApp.dockTile.badgeLabel`)
@MainActor
public final class AgentNotificationCenter {
    public static let shared = AgentNotificationCenter()

    nonisolated static let tabIDUserInfoKey = "mewty.tabID"
    nonisolated static let subagentIDUserInfoKey = "mewty.subagentID"
    nonisolated static let playSoundUserInfoKey = "mewty.playSound"
    nonisolated static let isTestUserInfoKey = "mewty.isTest"

    public private(set) var authorizationState: NotificationAuthorizationState
    public private(set) var lastDockBadgeLabel: String?

    private let backend: any AgentNotificationBackend
    private var activeTabIDProvider: (@MainActor () -> UUID?)?
    private var isAppActiveProvider: (@MainActor () -> Bool)?
    private var hasFetchedAuthorizationState = false
    private var hasRequestedAuthorizationThisLaunch = false
    private var inFlightAuthorizationTask: Task<NotificationAuthorizationState, Never>?
    private var tabClearGeneration: [UUID: UInt64] = [:]
    private var mainTabDeliveryGeneration: [UUID: UInt64] = [:]
    private var subagentDeliveryGeneration: [String: UInt64] = [:]
    private var deliveredSubagentIdentifiersByTab: [UUID: Set<String>] = [:]
    private nonisolated(unsafe) var appBecomeActiveObserver: (any NSObjectProtocol)?

    public init(backend: (any AgentNotificationBackend)? = nil) {
        let resolvedBackend = backend ?? SystemUserNotificationBackend()
        self.backend = resolvedBackend
        self.authorizationState = resolvedBackend.isAvailable ? .notDetermined : .unavailable

        if backend == nil {
            self.appBecomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    _ = await self?.refreshAuthorizationState()
                }
            }
        }
    }

    deinit {
        if let observer = appBecomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public static func notificationIdentifier(forTabID tabID: UUID, subagentID: String? = nil) -> String {
        if let subagentID, !subagentID.isEmpty {
            return "dev.mewty.tab.\(tabID.uuidString).subagent.\(subagentID)"
        }
        return "dev.mewty.tab.\(tabID.uuidString)"
    }

    /// Installs the `UNUserNotificationCenter` delegate for click-to-jump and foreground filtering.
    public func configure(
        activeTabIDProvider: @escaping @MainActor () -> UUID?,
        isAppActiveProvider: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? false },
        onSelectTarget: @escaping @MainActor (UUID, String?) -> Void
    ) {
        self.activeTabIDProvider = activeTabIDProvider
        self.isAppActiveProvider = isAppActiveProvider
        backend.installDelegate(
            activeTabIDProvider: activeTabIDProvider,
            isAppActiveProvider: isAppActiveProvider,
            onSelectTarget: onSelectTarget
        )
    }

    /// Queries the current macOS notification authorization status and notifies observers if changed.
    @discardableResult
    public func refreshAuthorizationState() async -> NotificationAuthorizationState {
        let next = await backend.fetchAuthorizationState()
        hasFetchedAuthorizationState = true
        updateAuthorizationState(next)
        return next
    }

    /// Coalesced macOS notification authorization request (concurrent callers share one prompt).
    @discardableResult
    public func requestAuthorization() async -> NotificationAuthorizationState {
        if let existing = inFlightAuthorizationTask {
            return await existing.value
        }
        hasRequestedAuthorizationThisLaunch = true
        let task = Task { @MainActor [weak self] () -> NotificationAuthorizationState in
            guard let self else { return .unavailable }
            let next = await self.backend.requestAuthorization()
            self.hasFetchedAuthorizationState = true
            self.updateAuthorizationState(next)
            self.inFlightAuthorizationTask = nil
            return next
        }
        inFlightAuthorizationTask = task
        return await task.value
    }

    /// Checks authorization and prompts once when `.notDetermined`.
    public func bootstrapIfNeeded() {
        guard backend.isAvailable else {
            updateAuthorizationState(.unavailable)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let state = await self.refreshAuthorizationState()
            if state == .notDetermined, !self.hasRequestedAuthorizationThisLaunch {
                _ = await self.requestAuthorization()
            }
        }
    }

    /// Delivers a structured agent notification with per-slot generation tokens so newer deliveries
    /// supersede stale in-flight posts and clearing/closing a tab cancels pending posts cleanly.
    public func deliver(_ payload: AgentNotificationPayload) {
        let rendered = Self.render(payload)
        let clearGen = tabClearGeneration[payload.tabID] ?? 0
        let subIdentifier = payload.subagentID.map { _ in rendered.identifier }

        let mainDeliveryGen: UInt64?
        let subDeliveryGen: UInt64?
        if let subIdentifier {
            subagentDeliveryGeneration[subIdentifier, default: 0] &+= 1
            subDeliveryGen = subagentDeliveryGeneration[subIdentifier]
            mainDeliveryGen = nil
        } else {
            mainTabDeliveryGeneration[payload.tabID, default: 0] &+= 1
            mainDeliveryGen = mainTabDeliveryGeneration[payload.tabID]
            subDeliveryGen = nil
        }

        guard backend.isAvailable else {
            if payload.bounceDock && !payload.isAppActive {
                backend.requestDockAttention()
            }
            if payload.playSound && !payload.isViewingTargetTab {
                backend.playFallbackBeep()
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.isDeliveryStillValid(
                tabID: payload.tabID,
                clearGen: clearGen,
                mainDeliveryGen: mainDeliveryGen,
                subIdentifier: subIdentifier,
                subDeliveryGen: subDeliveryGen
            ) else {
                return
            }

            var currentState = self.authorizationState
            if !self.hasFetchedAuthorizationState
                || (currentState == .notDetermined && !self.hasRequestedAuthorizationThisLaunch)
            {
                currentState = await self.refreshAuthorizationState()
                guard self.isDeliveryStillValid(
                    tabID: payload.tabID,
                    clearGen: clearGen,
                    mainDeliveryGen: mainDeliveryGen,
                    subIdentifier: subIdentifier,
                    subDeliveryGen: subDeliveryGen
                ) else {
                    return
                }
            }
            if currentState == .notDetermined
                && (self.inFlightAuthorizationTask != nil || !self.hasRequestedAuthorizationThisLaunch)
            {
                currentState = await self.requestAuthorization()
                guard self.isDeliveryStillValid(
                    tabID: payload.tabID,
                    clearGen: clearGen,
                    mainDeliveryGen: mainDeliveryGen,
                    subIdentifier: subIdentifier,
                    subDeliveryGen: subDeliveryGen
                ) else {
                    return
                }
            }

            // Re-check live focus after async authorization/fetch awaits so activating Mewty
            // while the permission modal was up does not beep or bounce in the user's face.
            let liveIsAppActive = self.isAppActiveProvider?() ?? payload.isAppActive
            let liveIsViewingTarget: Bool = if let activeTabProvider = self.activeTabIDProvider {
                liveIsAppActive && (activeTabProvider() == payload.tabID)
            } else {
                payload.isViewingTargetTab
            }
            guard !liveIsViewingTarget else { return }

            if payload.bounceDock && !liveIsAppActive {
                self.backend.requestDockAttention()
            }

            if currentState.canDeliverSystemBanners {
                let posted = await self.backend.post(rendered)
                if posted {
                    if !self.isDeliveryStillValid(
                        tabID: payload.tabID,
                        clearGen: clearGen,
                        mainDeliveryGen: mainDeliveryGen,
                        subIdentifier: subIdentifier,
                        subDeliveryGen: subDeliveryGen
                    ) {
                        self.backend.removeDeliveredAndPending(identifiers: [rendered.identifier])
                        return
                    }
                    if let subIdentifier {
                        self.deliveredSubagentIdentifiersByTab[payload.tabID, default: []].insert(subIdentifier)
                    }
                } else if payload.playSound {
                    self.backend.playFallbackBeep()
                }
            } else if payload.playSound {
                self.backend.playFallbackBeep()
            }
        }
    }

    /// Removes all delivered or pending macOS banners for a tab (including its subagents)
    /// and cancels any in-flight asynchronous deliveries for that tab.
    public func clearNotifications(forTabID tabID: UUID) {
        tabClearGeneration[tabID, default: 0] &+= 1
        var identifiers = [Self.notificationIdentifier(forTabID: tabID)]
        if let subIDs = deliveredSubagentIdentifiersByTab.removeValue(forKey: tabID) {
            identifiers.append(contentsOf: subIDs.sorted())
        }
        backend.removeDeliveredAndPending(identifiers: identifiers)
    }

    /// Removes a single subagent's delivered or pending notification banner and cancels
    /// any in-flight delivery for that subagent.
    public func clearNotification(forTabID tabID: UUID, subagentID: String) {
        let identifier = Self.notificationIdentifier(forTabID: tabID, subagentID: subagentID)
        subagentDeliveryGeneration[identifier, default: 0] &+= 1
        deliveredSubagentIdentifiersByTab[tabID]?.remove(identifier)
        backend.removeDeliveredAndPending(identifiers: [identifier])
    }

    /// Clears all notifications for a closed tab and evicts per-tab generation bookkeeping
    /// so dictionaries stay bounded over long app sessions.
    public func tabDidClose(tabID: UUID) {
        clearNotifications(forTabID: tabID)
        let prefix = "dev.mewty.tab.\(tabID.uuidString).subagent."
        tabClearGeneration.removeValue(forKey: tabID)
        mainTabDeliveryGeneration.removeValue(forKey: tabID)
        for key in Array(subagentDeliveryGeneration.keys) where key.hasPrefix(prefix) {
            subagentDeliveryGeneration.removeValue(forKey: key)
        }
    }

    /// Synchronizes the Mewty Dock icon badge with the current unread attention count.
    public func syncDockBadge(attentionCount: Int, enabled: Bool) {
        let nextLabel: String? = (enabled && attentionCount > 0) ? "\(attentionCount)" : nil
        guard nextLabel != lastDockBadgeLabel else { return }
        lastDockBadgeLabel = nextLabel
        backend.setDockBadgeLabel(nextLabel)
    }

    /// Clears the Dock icon badge unconditionally (e.g. on application termination).
    public func clearDockBadge() {
        lastDockBadgeLabel = nil
        backend.setDockBadgeLabel(nil)
    }

    /// Sends a visible test notification from Settings -> Agents so users can verify banner & sound delivery.
    @discardableResult
    public func sendTestNotification(playSound: Bool) async -> Bool {
        guard backend.isAvailable else {
            if playSound {
                backend.playFallbackBeep()
            }
            return false
        }

        var state = await refreshAuthorizationState()
        if state == .notDetermined {
            state = await requestAuthorization()
        }
        guard state.canDeliverSystemBanners else {
            return false
        }

        let testNotification = RenderedUserNotification(
            identifier: "dev.mewty.test",
            threadIdentifier: "dev.mewty.test",
            title: "Mewty Notifications Active",
            subtitle: "Coding Agents",
            body: "You'll be notified when background agents need input or finish tasks.",
            playSound: playSound,
            tabID: nil,
            subagentID: nil,
            isTest: true
        )
        return await backend.post(testNotification)
    }

    public func openSystemNotificationSettings() {
        backend.openSystemNotificationSettings()
    }

    // MARK: - Pure Content Rendering

    public static func render(_ payload: AgentNotificationPayload) -> RenderedUserNotification {
        let agentTitle = payload.agentKind.displayTitle
        let title = payload.tabTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTitle = title.isEmpty ? agentTitle : title

        let subtitle: String
        let body: String

        switch payload.trigger {
        case let .waitingInput(message):
            subtitle = payload.agentKind == .shell
                ? "Needs attention"
                : "\(agentTitle) · Needs attention"
            let cleaned = StringSanitizers.collapseWhitespace(message, maxLength: 180)
            body = cleaned.isEmpty ? "Waiting for your input or approval." : cleaned

        case let .completed(message):
            subtitle = payload.agentKind == .shell
                ? "Command finished"
                : "\(agentTitle) · Task finished"
            let cleaned = message.map { StringSanitizers.collapseWhitespace($0, maxLength: 180) } ?? ""
            body = cleaned.isEmpty ? "Ready for your next prompt." : cleaned

        case let .subagentWaitingInput(_, subagentName, message):
            let cleanName = StringSanitizers.collapseWhitespace(subagentName, maxLength: 48)
            let namePrefix = cleanName.isEmpty ? "Subagent" : cleanName
            subtitle = "\(agentTitle) · \(namePrefix) needs attention"
            let cleaned = StringSanitizers.collapseWhitespace(message, maxLength: 180)
            body = cleaned.isEmpty ? "Waiting for your input or approval." : cleaned

        case let .subagentError(_, subagentName, message):
            let cleanName = StringSanitizers.collapseWhitespace(subagentName, maxLength: 48)
            let namePrefix = cleanName.isEmpty ? "Subagent" : cleanName
            subtitle = "\(agentTitle) · \(namePrefix) failed"
            let cleaned = StringSanitizers.collapseWhitespace(message, maxLength: 180)
            body = cleaned.isEmpty ? "Subagent reported an error." : cleaned

        case let .desktopNotification(rawTitle, rawBody):
            let cleanTitle = StringSanitizers.collapseWhitespace(rawTitle, maxLength: 80)
            let cleanBody = StringSanitizers.collapseWhitespace(rawBody, maxLength: 180)
            let defaultSubtitle = payload.agentKind == .shell
                ? "Terminal Notification"
                : "\(agentTitle) · Notification"
            if cleanBody.isEmpty {
                subtitle = defaultSubtitle
                body = cleanTitle.isEmpty ? "Notification received." : cleanTitle
            } else {
                if !cleanTitle.isEmpty, cleanTitle.caseInsensitiveCompare(safeTitle) != .orderedSame {
                    subtitle = cleanTitle
                } else {
                    subtitle = defaultSubtitle
                }
                body = cleanBody
            }

        case .bell:
            subtitle = payload.agentKind == .shell
                ? "Terminal Bell"
                : "\(agentTitle) · Attention requested"
            body = "Terminal requested your attention."
        }

        return RenderedUserNotification(
            identifier: notificationIdentifier(forTabID: payload.tabID, subagentID: payload.subagentID),
            threadIdentifier: payload.tabID.uuidString,
            title: safeTitle,
            subtitle: subtitle,
            body: body,
            playSound: payload.playSound,
            tabID: payload.tabID,
            subagentID: payload.subagentID,
            isTest: false
        )
    }

    // MARK: - Helpers

    private func isDeliveryStillValid(
        tabID: UUID,
        clearGen: UInt64,
        mainDeliveryGen: UInt64?,
        subIdentifier: String?,
        subDeliveryGen: UInt64?
    ) -> Bool {
        // Evicted (closed) tabs drop out of `tabClearGeneration`; match only if clearGen matches.
        if (tabClearGeneration[tabID] ?? 0) != clearGen {
            return false
        }
        if let mainDeliveryGen, mainTabDeliveryGeneration[tabID] != mainDeliveryGen {
            return false
        }
        if let subIdentifier, let subDeliveryGen, subagentDeliveryGeneration[subIdentifier] != subDeliveryGen {
            return false
        }
        return true
    }

    private func updateAuthorizationState(_ next: NotificationAuthorizationState) {
        guard authorizationState != next else { return }
        authorizationState = next
        NotificationCenter.default.post(name: .mewtyNotificationAuthorizationDidChange, object: self)
    }
}

import AppKit
import Foundation
import OSLog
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
    public let playSound: Bool
    public let bounceDock: Bool

    public init(
        tabID: UUID,
        subagentID: String? = nil,
        tabTitle: String,
        agentKind: AgentKind,
        trigger: AgentNotificationTrigger,
        isAppActive: Bool,
        playSound: Bool,
        bounceDock: Bool
    ) {
        self.tabID = tabID
        self.subagentID = subagentID
        self.tabTitle = tabTitle
        self.agentKind = agentKind
        self.trigger = trigger
        self.isAppActive = isAppActive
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
        var activeTabIDProvider: (@MainActor () -> UUID?)?
        var isAppActiveProvider: (@MainActor () -> Bool)?
        var onSelectTarget: (@MainActor (UUID, String?) -> Void)?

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

            let isViewingTargetTab = await MainActor.run { [weak self] () -> Bool in
                guard let self,
                      self.isAppActiveProvider?() == true,
                      let targetTabString,
                      let activeID = self.activeTabIDProvider?()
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

            await MainActor.run { [weak self] in
                self?.onSelectTarget?(tabID, subagentID)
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
        bridge.activeTabIDProvider = activeTabIDProvider
        bridge.isAppActiveProvider = isAppActiveProvider
        bridge.onSelectTarget = onSelectTarget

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
        if #available(macOS 12.0, *) {
            content.interruptionLevel = .active
        }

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
/// - Native `UNUserNotificationCenter` banners with per-tab deduplication & click-to-jump routing
/// - Single non-duplicated notification sound (falling back to `NSSound.beep()` when banners are unavailable)
/// - Background Dock bounce (`requestUserAttention`) for intervention alerts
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
    private var hasRequestedAuthorizationThisLaunch = false

    public init(backend: (any AgentNotificationBackend)? = nil) {
        let resolvedBackend = backend ?? SystemUserNotificationBackend()
        self.backend = resolvedBackend
        self.authorizationState = resolvedBackend.isAvailable ? .notDetermined : .unavailable
    }

    public static func notificationIdentifier(forTabID tabID: UUID) -> String {
        "dev.mewty.tab.\(tabID.uuidString)"
    }

    /// Installs the `UNUserNotificationCenter` delegate for click-to-jump and foreground filtering.
    public func configure(
        activeTabIDProvider: @escaping @MainActor () -> UUID?,
        isAppActiveProvider: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? false },
        onSelectTarget: @escaping @MainActor (UUID, String?) -> Void
    ) {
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
        updateAuthorizationState(next)
        return next
    }

    /// Requests macOS notification authorization (`.alert`, `.sound`, `.badge`) if available.
    @discardableResult
    public func requestAuthorization() async -> NotificationAuthorizationState {
        hasRequestedAuthorizationThisLaunch = true
        let next = await backend.requestAuthorization()
        updateAuthorizationState(next)
        return next
    }

    /// Checks authorization on startup and prompts once when `.notDetermined` and notifications are enabled.
    public func bootstrapIfNeeded(notificationsEnabled: Bool) {
        guard backend.isAvailable else {
            updateAuthorizationState(.unavailable)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let state = await self.refreshAuthorizationState()
            if notificationsEnabled, state == .notDetermined, !self.hasRequestedAuthorizationThisLaunch {
                _ = await self.requestAuthorization()
            }
        }
    }

    /// Delivers a structured agent notification with smart banner/sound/Dock-bounce coordination
    /// (avoiding duplicate sounds when a macOS banner plays its own sound).
    public func deliver(_ payload: AgentNotificationPayload) {
        if payload.bounceDock && !payload.isAppActive {
            backend.requestDockAttention()
        }

        let rendered = Self.render(payload)
        guard backend.isAvailable else {
            if payload.playSound && !payload.isAppActive {
                backend.playFallbackBeep()
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var currentState = await self.refreshAuthorizationState()
            if currentState == .notDetermined && !self.hasRequestedAuthorizationThisLaunch {
                currentState = await self.requestAuthorization()
            }

            if currentState.canDeliverSystemBanners {
                let posted = await self.backend.post(rendered)
                if !posted && payload.playSound && !payload.isAppActive {
                    self.backend.playFallbackBeep()
                }
            } else if payload.playSound && !payload.isAppActive {
                self.backend.playFallbackBeep()
            }
        }
    }

    /// Removes any delivered or pending macOS banners for a tab once viewed, resumed, or closed.
    public func clearNotifications(forTabID tabID: UUID) {
        backend.removeDeliveredAndPending(identifiers: [Self.notificationIdentifier(forTabID: tabID)])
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
        let agentTitle = AgentIntegrationDescriptor.displayTitle(for: payload.agentKind)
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

        case let .desktopNotification(rawTitle, rawBody):
            let cleanTitle = StringSanitizers.collapseWhitespace(rawTitle, maxLength: 80)
            let cleanBody = StringSanitizers.collapseWhitespace(rawBody, maxLength: 180)
            if !cleanTitle.isEmpty, cleanTitle.caseInsensitiveCompare(safeTitle) != .orderedSame {
                subtitle = cleanTitle
            } else {
                subtitle = payload.agentKind == .shell ? "Terminal Notification" : "\(agentTitle) · Notification"
            }
            body = cleanBody.isEmpty ? (cleanTitle.isEmpty ? "Notification received." : cleanTitle) : cleanBody

        case .bell:
            subtitle = payload.agentKind == .shell
                ? "Terminal Bell"
                : "\(agentTitle) · Attention requested"
            body = "Terminal requested your attention."
        }

        return RenderedUserNotification(
            identifier: notificationIdentifier(forTabID: payload.tabID),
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

    private func updateAuthorizationState(_ next: NotificationAuthorizationState) {
        guard authorizationState != next else { return }
        authorizationState = next
        NotificationCenter.default.post(name: .mewtyNotificationAuthorizationDidChange, object: self)
    }
}

import Foundation

/// Tells the user what a tab and its subagents ask for: each thing once, and only until it has been seen.
@MainActor
final class TabAlerts {
    weak var session: TerminalSession?

    private let settings: MewtySettings
    private var ledger = AlertLedger()

    init(settings: MewtySettings) {
        self.settings = settings
    }

    func apply(_ outcome: AgentStatusTransitionOutcome) {
        if outcome.shouldClearDeliveredNotification {
            withdraw()
        }
        if let trigger = outcome.notificationTrigger {
            send(trigger, bounceDock: outcome.shouldRequestUserAttention)
        }
    }

    func ringBell() {
        guard let attention = session?.attention, !attention.isViewedByUser, attention.notifyWhenWaitingInput else {
            return
        }
        send(.bell, bounceDock: !attention.isAppActive)
    }

    /// Takes back what was said about the tab itself.
    func withdraw() {
        guard let session else { return }
        let hasDeliveredBanner = ledger.withdrawBanners()
        if hasDeliveredBanner || session.hasUnreadNotification {
            session.presenter?.sessionDidClearNotifications(session)
        }
    }

    /// Forgets what has been said, for an agent that has nothing to do with the last one.
    func reset() {
        ledger = AlertLedger()
    }

    private func send(_ trigger: AgentNotificationTrigger, bounceDock: Bool) {
        guard let session else { return }
        if let category = AlertLedger.Category(ofTabAlert: trigger),
           !ledger.admitTabAlert(category, isBell: trigger == .bell)
        {
            return
        }

        ledger.recordDelivery()
        session.presenter?.session(session, didEmitNotification: AgentNotificationPayload(
            tabID: session.id,
            subagentID: trigger.subagentID,
            tabTitle: session.displayTitle,
            agentKind: session.agentKind,
            trigger: trigger,
            isAppActive: session.attention.isAppActive,
            isTabSelected: session.isTabSelected,
            playSound: settings.values.notificationSoundEnabled,
            bounceDock: bounceDock
        ))
    }

    // MARK: - Subagents

    /// Records everything subagents currently ask for as already seen, so leaving the tab later
    /// does not announce it again. Returns whether there were errors nobody had seen.
    func markSubagentsSeen() -> Bool {
        guard let subagents = session?.subagentTracker else { return false }
        ledger.markWaitingSubagentsSeen(subagents.nodes.filter(\.isWaitingInput).map(\.id))
        return subagents.acknowledgeErrors()
    }

    func reviewSubagents() {
        guard let session else { return }
        let waiting = session.subagents.filter(\.isWaitingInput)
        let failed = session.subagents.filter(\.hasUnseenError)

        let settled = ledger.settleSubagents(waiting: Set(waiting.map(\.id)), failed: Set(failed.map(\.id)))
        for id in settled {
            session.presenter?.session(session, didClearSubagentNotification: id)
        }

        let attention = session.attention
        guard !attention.isViewedByUser else {
            _ = markSubagentsSeen()
            return
        }
        guard attention.notifyWhenWaitingInput else { return }

        for node in waiting where ledger.announceWaitingSubagent(node.id) {
            let message = node.displayDetail ?? "Waiting for input"
            send(
                .subagentWaitingInput(subagentID: node.id, subagentName: node.name, message: message),
                bounceDock: !attention.isAppActive
            )
        }
        for node in failed where ledger.announceFailedSubagent(node.id) {
            let message = node.displayDetail ?? "Subagent reported an error"
            send(
                .subagentError(subagentID: node.id, subagentName: node.name, message: message),
                bounceDock: !attention.isAppActive
            )
        }
    }
}

private extension AgentNotificationTrigger {
    var subagentID: String? {
        switch self {
        case let .subagentWaitingInput(id, _, _), let .subagentError(id, _, _): id
        case .waitingInput, .completed, .desktopNotification, .bell: nil
        }
    }
}

private extension AlertLedger.Category {
    /// `nil` for an alert about a subagent, which never counts as a repetition of another.
    init?(ofTabAlert trigger: AgentNotificationTrigger) {
        switch trigger {
        case .completed:
            self = .completed
        case let .desktopNotification(title, body):
            let isAboutCompletion = AgentStatusTelemetry.classifyNotification(title: title, body: body) == .idle
            self = isAboutCompletion ? .completed : .waitingOrAttention
        case .waitingInput, .bell:
            self = .waitingOrAttention
        case .subagentWaitingInput, .subagentError:
            return nil
        }
    }
}

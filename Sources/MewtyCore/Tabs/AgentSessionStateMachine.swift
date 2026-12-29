import Foundation
import GhosttyTerminal

/// Explicit priority hierarchy for status signal sources, replacing ad-hoc boolean flags.
public enum SignalAuthority: Int, Comparable, Equatable, Sendable {
    case none = 0
    case screenOrLog = 1
    case titleSpinner = 2
    case progressOSC94 = 3
    case hook = 4

    public static func < (lhs: SignalAuthority, rhs: SignalAuthority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Side-effect directives emitted by `AgentSessionStateMachine` transitions so `TerminalSession`
/// can coordinate presenter alerts, macOS notifications, and zero-hook turn monitoring without
/// duplicating status logic.
public struct AgentStatusTransitionOutcome: Equatable, Sendable {
    public let changed: Bool
    public let shouldRequestUserAttention: Bool
    public let notificationTrigger: AgentNotificationTrigger?
    public let shouldClearDeliveredNotification: Bool
    public let shouldStopZeroHookTurnTracking: Bool
    public let shouldStartZeroHookTurnObserver: Bool

    public static let noChange = AgentStatusTransitionOutcome(
        changed: false,
        shouldRequestUserAttention: false,
        notificationTrigger: nil,
        shouldClearDeliveredNotification: false,
        shouldStopZeroHookTurnTracking: false,
        shouldStartZeroHookTurnObserver: false
    )

    public init(
        changed: Bool,
        shouldRequestUserAttention: Bool = false,
        notificationTrigger: AgentNotificationTrigger? = nil,
        shouldClearDeliveredNotification: Bool = false,
        shouldStopZeroHookTurnTracking: Bool = false,
        shouldStartZeroHookTurnObserver: Bool = false
    ) {
        self.changed = changed
        self.shouldRequestUserAttention = shouldRequestUserAttention
        self.notificationTrigger = notificationTrigger
        self.shouldClearDeliveredNotification = shouldClearDeliveredNotification
        self.shouldStopZeroHookTurnTracking = shouldStopZeroHookTurnTracking
        self.shouldStartZeroHookTurnObserver = shouldStartZeroHookTurnObserver
    }
}

/// Pure, syscall-free state-fusion reducer for one terminal/agent tab.
///
/// Unifies Hook events (`HookEvent`), OSC 9;4 progress reports, OSC 0/2 window titles,
/// OSC 9/777 desktop notifications, log-inferred statuses, and visible screen-tail fallbacks
/// under a single status transition reducer and explicit `SignalAuthority`.
public struct AgentSessionStateMachine: Equatable, Sendable {
    public private(set) var agentKind: AgentKind
    public private(set) var status: AgentStatus
    public private(set) var authority: SignalAuthority
    public private(set) var titleHadActiveSpinner: Bool
    public private(set) var oscTitle: String?
    public private(set) var agentTitle: String?
    public private(set) var titleBeforeLastCommand: String?
    public private(set) var latestNotification: String?
    public private(set) var hasUnreadNotification: Bool

    public init(agentKind: AgentKind = .shell, status: AgentStatus = .idle) {
        self.agentKind = agentKind
        self.status = status
        self.authority = .none
        self.titleHadActiveSpinner = false
        self.oscTitle = nil
        self.agentTitle = nil
        self.titleBeforeLastCommand = nil
        self.latestNotification = nil
        self.hasUnreadNotification = false
    }

    public var hasHookOwnership: Bool {
        authority == .hook
    }

    public var hasProgressOrHookOwnership: Bool {
        authority >= .progressOSC94
    }

    // MARK: - Basic Mutators

    @discardableResult
    public mutating func setAgentKind(_ nextKind: AgentKind) -> Bool {
        guard agentKind != nextKind else { return false }
        agentKind = nextKind
        return true
    }

    public mutating func recordTitleBeforeCommand() {
        titleBeforeLastCommand = oscTitle
    }

    /// Resets per-run telemetry authority and spinner tracking whenever a fresh agent run
    /// starts in a tab (`.shell -> agent` transition or replacing an active agent PID).
    public mutating func resetTelemetryFlagsForNewAgentRun(clearAgentTitle: Bool) {
        authority = .none
        titleHadActiveSpinner = false
        if clearAgentTitle {
            agentTitle = nil
        }
    }

    @discardableResult
    public mutating func clearAgentTitle() -> Bool {
        guard agentTitle != nil else { return false }
        agentTitle = nil
        return true
    }

    /// Updates `agentTitle` from a transcript or sidecar metadata store (e.g. Agy
    /// `conversation_summaries.db`, Claude `custom-title`, Codex `session_index.jsonl`,
    /// Pi `session_info`). During `.initialReplay`, preserves any live OSC title already set.
    @discardableResult
    public mutating func applyLogTitle(_ rawTitle: String, isInitialReplay: Bool) -> Bool {
        guard agentKind != .shell else { return false }
        guard let cleaned = AgentStatusTelemetry.sanitizedAgentTitle(rawTitle, agentKind: agentKind) else {
            return false
        }
        if isInitialReplay && agentTitle != nil {
            return false
        }
        guard agentTitle != cleaned else { return false }
        agentTitle = cleaned
        return true
    }

    @discardableResult
    public mutating func markNotificationsRead() -> Bool {
        guard hasUnreadNotification else { return false }
        hasUnreadNotification = false
        return true
    }

    /// Unified reset used when returning a tab to shell or after a watched agent exits.
    @discardableResult
    public mutating func resetRun(fallbackAgentKind: AgentKind, clearOSCTitle: Bool) -> Bool {
        var changed = false
        authority = .none
        titleHadActiveSpinner = false
        titleBeforeLastCommand = nil

        if agentTitle != nil {
            agentTitle = nil
            changed = true
        }
        if clearOSCTitle && oscTitle != nil {
            oscTitle = nil
            changed = true
        }
        if agentKind != fallbackAgentKind {
            agentKind = fallbackAgentKind
            changed = true
        }
        if status != .idle {
            status = .idle
            changed = true
        }
        if hasUnreadNotification {
            hasUnreadNotification = false
            changed = true
        }
        if latestNotification != nil {
            latestNotification = nil
            changed = true
        }
        return changed
    }

    // MARK: - Signal Handlers

    /// Fuses a Hook event (`HookEvent`) with highest authority (`.hook`).
    public mutating func applyHookEvent(
        _ event: HookEvent,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        var changed = false
        var shouldRequestAttention = false
        var notificationTrigger: AgentNotificationTrigger?
        var shouldClearDelivered = false
        var shouldStopTracking = false
        let isUnfocused = !isTabSelected || !isAppActive

        if let incomingAgent = event.agent, incomingAgent != .shell, agentKind != incomingAgent {
            agentKind = incomingAgent
            changed = true
        }

        let incomingNote = event.notificationMessage ?? event.notificationTitle
        let cleanedNote = incomingNote?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyNote = (cleanedNote?.isEmpty == false) ? cleanedNote : nil

        switch event.event {
        case .running:
            authority = .hook
            shouldStopTracking = true
            let result = transitionStatus(
                to: .running,
                notification: nonEmptyNote,
                clearNotificationIfNil: true,
                markUnreadWhenUnfocused: false,
                isUnfocused: isUnfocused,
                notifyWhenWaitingInput: notifyWhenWaitingInput,
                notifyWhenCompleted: notifyWhenCompleted,
                isAppActive: isAppActive
            )
            changed = changed || result.changed
            shouldClearDelivered = result.shouldClearDeliveredNotification

        case .waitingInput:
            authority = .hook
            shouldStopTracking = true
            let result = transitionStatus(
                to: .waitingInput,
                notification: nonEmptyNote,
                clearNotificationIfNil: false,
                markUnreadWhenUnfocused: true,
                isUnfocused: isUnfocused,
                notifyWhenWaitingInput: notifyWhenWaitingInput,
                notifyWhenCompleted: notifyWhenCompleted,
                isAppActive: isAppActive
            )
            changed = changed || result.changed
            shouldRequestAttention = result.shouldRequestUserAttention
            notificationTrigger = result.notificationTrigger

        case .idle:
            authority = .hook
            shouldStopTracking = true
            let shouldMarkUnread = (status == .running) || (nonEmptyNote != nil)
            let result = transitionStatus(
                to: .idle,
                notification: nonEmptyNote,
                clearNotificationIfNil: false,
                markUnreadWhenUnfocused: shouldMarkUnread,
                isUnfocused: isUnfocused,
                notifyWhenWaitingInput: notifyWhenWaitingInput,
                notifyWhenCompleted: notifyWhenCompleted,
                isAppActive: isAppActive
            )
            changed = changed || result.changed
            notificationTrigger = result.notificationTrigger

        case .sessionEnd:
            authority = .none
            titleHadActiveSpinner = false
            shouldStopTracking = true
            shouldClearDelivered = true
            if hasUnreadNotification {
                hasUnreadNotification = false
                changed = true
            }
            if latestNotification != nil {
                latestNotification = nil
                changed = true
            }
            if status != .idle {
                status = .idle
                changed = true
            }

        case .subagentStart:
            authority = .hook
            shouldStopTracking = true
            if status == .idle {
                let result = transitionStatus(
                    to: .running,
                    notification: nonEmptyNote,
                    clearNotificationIfNil: true,
                    markUnreadWhenUnfocused: false,
                    isUnfocused: isUnfocused,
                    notifyWhenWaitingInput: notifyWhenWaitingInput,
                    notifyWhenCompleted: notifyWhenCompleted,
                    isAppActive: isAppActive
                )
                changed = changed || result.changed
                shouldClearDelivered = result.shouldClearDeliveredNotification
            } else if let nonEmptyNote, latestNotification != nonEmptyNote {
                latestNotification = nonEmptyNote
                changed = true
            }

        case .subagentStop:
            authority = .hook
            if let nonEmptyNote, latestNotification != nonEmptyNote {
                latestNotification = nonEmptyNote
                changed = true
            }
        }

        return AgentStatusTransitionOutcome(
            changed: changed,
            shouldRequestUserAttention: shouldRequestAttention,
            notificationTrigger: notificationTrigger,
            shouldClearDeliveredNotification: shouldClearDelivered,
            shouldStopZeroHookTurnTracking: shouldStopTracking,
            shouldStartZeroHookTurnObserver: false
        )
    }

    /// Fuses an OSC 9;4 progress report. Strictly ignored when `agentKind == .shell`
    /// so plain shell commands (`brew`, `cargo`) never pollute shell status or block
    /// zero-hook detection for a coding agent launched later in the same tab.
    public mutating func applyProgressReport(
        state: TerminalProgressState,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        guard agentKind != .shell else { return .noChange }

        if authority < .progressOSC94 {
            authority = .progressOSC94
        }

        guard authority < .hook else {
            return AgentStatusTransitionOutcome(
                changed: false,
                shouldStopZeroHookTurnTracking: true
            )
        }

        let nextStatus = AgentStatusTelemetry.status(forProgressState: state)
        let markUnread = nextStatus == .waitingInput || (nextStatus == .idle && status == .running)
        let note: String? = (state == .error) ? "Agent reported an error" : nil
        let result = transitionStatus(
            to: nextStatus,
            notification: note,
            clearNotificationIfNil: nextStatus == .running,
            markUnreadWhenUnfocused: markUnread,
            isUnfocused: !isTabSelected || !isAppActive,
            notifyWhenWaitingInput: notifyWhenWaitingInput,
            notifyWhenCompleted: notifyWhenCompleted,
            isAppActive: isAppActive
        )
        return AgentStatusTransitionOutcome(
            changed: result.changed,
            shouldRequestUserAttention: result.shouldRequestUserAttention,
            notificationTrigger: result.notificationTrigger,
            shouldClearDeliveredNotification: result.shouldClearDeliveredNotification,
            shouldStopZeroHookTurnTracking: true,
            shouldStartZeroHookTurnObserver: false
        )
    }

    /// Fuses an OSC 0/2 window title update into `oscTitle`, sanitized `agentTitle`, and
    /// optional title-spinner telemetry when neither Hooks nor OSC 9;4 own the session.
    public mutating func applyTitle(
        _ rawTitle: String,
        allowShellProgramsToSetTitle: Bool,
        hasTrackedAgent: Bool,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, oscTitle != trimmed else { return .noChange }
        oscTitle = trimmed

        var changed = (agentKind == .shell && allowShellProgramsToSetTitle)

        if agentKind != .shell {
            if let nextAgentTitle = AgentStatusTelemetry.sanitizedAgentTitle(trimmed, agentKind: agentKind),
               agentTitle != nextAgentTitle
            {
                agentTitle = nextAgentTitle
                changed = true
            }
        }

        guard !hasProgressOrHookOwnership && (agentKind != .shell || hasTrackedAgent) else {
            return AgentStatusTransitionOutcome(changed: changed)
        }

        return applyTitleTelemetry(
            trimmed,
            isTabSelected: isTabSelected,
            isAppActive: isAppActive,
            notifyWhenWaitingInput: notifyWhenWaitingInput,
            notifyWhenCompleted: notifyWhenCompleted,
            priorChanged: changed
        )
    }

    /// Promotes a live OSC title emitted right before `libproc` attached into `agentTitle`
    /// and runs initial title telemetry without clobbering higher-authority signals.
    public mutating func promoteInitialOSCTitleIfNeeded(
        for detectedAgent: AgentKind,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        guard agentTitle == nil,
              let latestOsc = oscTitle,
              latestOsc != titleBeforeLastCommand
        else { return .noChange }

        var changed = false
        if let cleaned = AgentStatusTelemetry.sanitizedAgentTitle(latestOsc, agentKind: detectedAgent) {
            agentTitle = cleaned
            changed = true
        }

        guard !hasProgressOrHookOwnership else {
            return AgentStatusTransitionOutcome(changed: changed)
        }

        return applyTitleTelemetry(
            latestOsc,
            isTabSelected: isTabSelected,
            isAppActive: isAppActive,
            notifyWhenWaitingInput: notifyWhenWaitingInput,
            notifyWhenCompleted: notifyWhenCompleted,
            priorChanged: changed
        )
    }

    private mutating func applyTitleTelemetry(
        _ title: String,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool,
        priorChanged: Bool
    ) -> AgentStatusTransitionOutcome {
        let signal = AgentStatusTelemetry.classifyTitle(title, previouslyHadSpinner: titleHadActiveSpinner)
        titleHadActiveSpinner = signal.hasActiveSpinner
        if signal.hasActiveSpinner {
            if authority < .titleSpinner {
                authority = .titleSpinner
            }
        } else if authority == .titleSpinner {
            authority = .none
        }

        guard let nextStatus = signal.status else {
            return AgentStatusTransitionOutcome(changed: priorChanged)
        }

        let markUnread = nextStatus == .waitingInput || (nextStatus == .idle && status == .running)
        let result = transitionStatus(
            to: nextStatus,
            notification: nil,
            clearNotificationIfNil: nextStatus == .running,
            markUnreadWhenUnfocused: markUnread,
            isUnfocused: !isTabSelected || !isAppActive,
            notifyWhenWaitingInput: notifyWhenWaitingInput,
            notifyWhenCompleted: notifyWhenCompleted,
            isAppActive: isAppActive
        )

        return AgentStatusTransitionOutcome(
            changed: priorChanged || result.changed,
            shouldRequestUserAttention: result.shouldRequestUserAttention,
            notificationTrigger: result.notificationTrigger,
            shouldClearDeliveredNotification: result.shouldClearDeliveredNotification,
            shouldStopZeroHookTurnTracking: result.shouldStopZeroHookTurnTracking,
            shouldStartZeroHookTurnObserver: nextStatus == .running && !signal.hasActiveSpinner
        )
    }

    /// Fuses an OSC 9 / OSC 777 desktop notification.
    public mutating func applyDesktopNotification(
        title: String,
        body: String,
        summary: String,
        hasTrackedAgent: Bool,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        let isUnfocused = !isTabSelected || !isAppActive
        let inferred = AgentStatusTelemetry.classifyNotification(title: title, body: body)

        if !hasHookOwnership && (agentKind != .shell || hasTrackedAgent) {
            let result = transitionStatus(
                to: inferred,
                notification: summary,
                clearNotificationIfNil: false,
                markUnreadWhenUnfocused: true,
                isUnfocused: isUnfocused,
                notifyWhenWaitingInput: notifyWhenWaitingInput,
                notifyWhenCompleted: notifyWhenCompleted,
                isAppActive: isAppActive
            )
            let trigger: AgentNotificationTrigger?
            if result.notificationTrigger != nil {
                trigger = .desktopNotification(title: title, body: body)
            } else if isUnfocused && inferred == .idle && notifyWhenCompleted {
                trigger = .desktopNotification(title: title, body: body)
            } else {
                trigger = nil
            }
            return AgentStatusTransitionOutcome(
                changed: result.changed,
                shouldRequestUserAttention: result.shouldRequestUserAttention,
                notificationTrigger: trigger,
                shouldClearDeliveredNotification: result.shouldClearDeliveredNotification,
                shouldStopZeroHookTurnTracking: result.shouldStopZeroHookTurnTracking,
                shouldStartZeroHookTurnObserver: result.shouldStartZeroHookTurnObserver
            )
        }

        var changed = false
        if latestNotification != summary {
            latestNotification = summary
            changed = true
        }
        if isUnfocused && !hasUnreadNotification {
            hasUnreadNotification = true
            changed = true
        }

        var trigger: AgentNotificationTrigger?
        var shouldRequestAttention = false
        if isUnfocused {
            if inferred == .waitingInput && notifyWhenWaitingInput {
                trigger = .desktopNotification(title: title, body: body)
                shouldRequestAttention = !isAppActive
            } else if inferred == .idle && notifyWhenCompleted {
                trigger = .desktopNotification(title: title, body: body)
            }
        }
        return AgentStatusTransitionOutcome(
            changed: changed,
            shouldRequestUserAttention: shouldRequestAttention,
            notificationTrigger: trigger
        )
    }

    /// Fuses lower-priority telemetry (JSONL log status, visible screen tail, bell fallback,
    /// or user prompt submission) when neither Hooks nor OSC 9;4 own the session.
    public mutating func applyTelemetryStatus(
        _ nextStatus: AgentStatus,
        notification: String?,
        markUnreadWhenUnfocused: Bool,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        guard !hasProgressOrHookOwnership else { return .noChange }
        if authority < .screenOrLog {
            authority = .screenOrLog
        }
        return transitionStatus(
            to: nextStatus,
            notification: notification,
            clearNotificationIfNil: nextStatus == .running,
            markUnreadWhenUnfocused: markUnreadWhenUnfocused,
            isUnfocused: !isTabSelected || !isAppActive,
            notifyWhenWaitingInput: notifyWhenWaitingInput,
            notifyWhenCompleted: notifyWhenCompleted,
            isAppActive: isAppActive
        )
    }

    // MARK: - Single Unified Status Transition Reducer

    private mutating func transitionStatus(
        to nextStatus: AgentStatus,
        notification: String?,
        clearNotificationIfNil: Bool,
        markUnreadWhenUnfocused: Bool,
        isUnfocused: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool,
        isAppActive: Bool
    ) -> AgentStatusTransitionOutcome {
        var changed = false
        var shouldRequestAttention = false
        var notificationTrigger: AgentNotificationTrigger?
        var shouldClearDelivered = false
        var shouldStopTracking = false
        let nonEmptyNote = (notification?.isEmpty == false) ? notification : nil

        switch nextStatus {
        case .running:
            shouldClearDelivered = true
            if status != .running {
                status = .running
                changed = true
            }
            if hasUnreadNotification {
                hasUnreadNotification = false
                changed = true
            }
            if let nonEmptyNote {
                if latestNotification != nonEmptyNote {
                    latestNotification = nonEmptyNote
                    changed = true
                }
            } else if clearNotificationIfNil && latestNotification != nil {
                latestNotification = nil
                changed = true
            }

        case .waitingInput:
            shouldStopTracking = true
            let wasWaiting = (status == .waitingInput)
            if status != .waitingInput {
                status = .waitingInput
                changed = true
            }
            let resolvedNote = nonEmptyNote ?? latestNotification ?? "Waiting for input"
            if latestNotification != resolvedNote {
                latestNotification = resolvedNote
                changed = true
            }
            if markUnreadWhenUnfocused && isUnfocused && !hasUnreadNotification {
                hasUnreadNotification = true
                changed = true
            }
            if !wasWaiting && notifyWhenWaitingInput && isUnfocused {
                notificationTrigger = .waitingInput(message: resolvedNote)
                shouldRequestAttention = !isAppActive
            }

        case .idle:
            shouldStopTracking = true
            let wasRunning = (status == .running)
            let wasWaiting = (status == .waitingInput)
            if status != .idle {
                status = .idle
                changed = true
            }
            if let nonEmptyNote {
                if latestNotification != nonEmptyNote {
                    latestNotification = nonEmptyNote
                    changed = true
                }
            } else if wasWaiting || latestNotification == "Waiting for input" {
                if latestNotification != nil {
                    latestNotification = nil
                    changed = true
                }
            }

            let shouldNotifyCompletion = wasRunning && agentKind != .shell && notifyWhenCompleted && isUnfocused
            if shouldNotifyCompletion {
                notificationTrigger = .completed(message: nonEmptyNote)
                if !hasUnreadNotification {
                    hasUnreadNotification = true
                    changed = true
                }
            } else if markUnreadWhenUnfocused && isUnfocused && !hasUnreadNotification {
                hasUnreadNotification = true
                changed = true
            } else if !isUnfocused && hasUnreadNotification {
                hasUnreadNotification = false
                changed = true
            }
        }

        return AgentStatusTransitionOutcome(
            changed: changed,
            shouldRequestUserAttention: shouldRequestAttention,
            notificationTrigger: notificationTrigger,
            shouldClearDeliveredNotification: shouldClearDelivered,
            shouldStopZeroHookTurnTracking: shouldStopTracking,
            shouldStartZeroHookTurnObserver: false
        )
    }
}

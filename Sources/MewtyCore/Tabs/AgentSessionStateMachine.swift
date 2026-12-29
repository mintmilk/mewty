import Foundation
import GhosttyTerminal

/// Explicit priority hierarchy for status signal sources.
public enum SignalAuthority: Int, Comparable, Equatable, Sendable {
    case none = 0
    case screenOrLog = 1
    case titleSpinner = 2
    case progressOSC94 = 3

    public static func < (lhs: SignalAuthority, rhs: SignalAuthority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Side-effect directives emitted by `AgentSessionStateMachine` transitions so `TerminalSession`
/// can coordinate presenter alerts, macOS notifications, and screen turn monitoring cleanly.
public struct AgentStatusTransitionOutcome: Equatable, Sendable {
    public let changed: Bool
    public let shouldRequestUserAttention: Bool
    public let notificationTrigger: AgentNotificationTrigger?
    public let shouldClearDeliveredNotification: Bool
    public let shouldStopScreenTurnMonitor: Bool

    public static let noChange = AgentStatusTransitionOutcome(
        changed: false,
        shouldRequestUserAttention: false,
        notificationTrigger: nil,
        shouldClearDeliveredNotification: false,
        shouldStopScreenTurnMonitor: false
    )

    public init(
        changed: Bool,
        shouldRequestUserAttention: Bool = false,
        notificationTrigger: AgentNotificationTrigger? = nil,
        shouldClearDeliveredNotification: Bool = false,
        shouldStopScreenTurnMonitor: Bool = false
    ) {
        self.changed = changed
        self.shouldRequestUserAttention = shouldRequestUserAttention
        self.notificationTrigger = notificationTrigger
        self.shouldClearDeliveredNotification = shouldClearDeliveredNotification
        self.shouldStopScreenTurnMonitor = shouldStopScreenTurnMonitor
    }
}

/// Pure, syscall-free state-fusion reducer for one terminal/agent tab.
///
/// Unifies OSC 9;4 progress reports, OSC 0/2 window titles, OSC 9/777 desktop notifications,
/// log-inferred statuses, and visible screen-tail fallbacks under a single status transition
/// reducer and explicit `SignalAuthority` without modifying external agents.
public struct AgentSessionStateMachine: Equatable, Sendable {
    private static let defaultWaitingNote = "Waiting for input"

    public private(set) var agentKind: AgentKind
    public private(set) var status: AgentStatus
    public private(set) var authority: SignalAuthority
    public private(set) var titleHadActiveSpinner: Bool
    public private(set) var oscTitle: String?
    public private(set) var agentTitle: String?
    public private(set) var titleBeforeLastCommand: String?
    public private(set) var latestNotification: String?
    public private(set) var hasUnreadNotification: Bool
    public private(set) var hasCompletedTurn: Bool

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
        self.hasCompletedTurn = false
    }

    public var hasProgressOwnership: Bool {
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
        hasCompletedTurn = false
        if clearAgentTitle {
            agentTitle = nil
        }
    }

    /// Updates `agentTitle` from a transcript or sidecar metadata store (e.g. Agy
    /// `conversation_summaries.db`, Claude `custom-title`, Codex `session_index.jsonl`,
    /// Pi `session_info`). Authoritative live updates always take effect; during initial replay,
    /// preserves a non-nil OSC title only when `allowOverrideExisting` is false.
    @discardableResult
    public mutating func applyLogTitle(
        _ rawTitle: String,
        isInitialReplay: Bool,
        allowOverrideExisting: Bool = false
    ) -> Bool {
        guard agentKind != .shell else { return false }
        guard let cleaned = AgentStatusTelemetry.sanitizedAgentTitle(rawTitle, agentKind: agentKind) else {
            return false
        }
        if isInitialReplay && !allowOverrideExisting && agentTitle != nil {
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
        hasCompletedTurn = false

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

    /// Fuses an OSC 9;4 progress report. Strictly ignored when `agentKind == .shell`
    /// so plain shell commands (`brew`, `cargo`) never pollute shell status or block
    /// telemetry for a coding agent launched later in the same tab.
    ///
    /// Releases `.progressOSC94` authority back to `.none` on `.remove` so a single progress
    /// burst from a sub-tool never permanently disables title/log/screen telemetry afterward.
    /// A `.remove` with no progress to end says nothing about the agent, so it is ignored rather
    /// than overriding the status another signal reported.
    public mutating func applyProgressReport(
        state: TerminalProgressState,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        guard agentKind != .shell else { return .noChange }

        if state == .remove {
            guard hasProgressOwnership else { return .noChange }
            authority = .none
        } else if authority < .progressOSC94 {
            authority = .progressOSC94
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
            shouldStopScreenTurnMonitor: true
        )
    }

    /// Fuses an OSC 0/2 window title update into `oscTitle`, sanitized `agentTitle`, and
    /// optional title-spinner telemetry when OSC 9;4 does not currently own the session.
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
        guard !trimmed.isEmpty else { return .noChange }
        let titleChanged = (oscTitle != trimmed)
        let needsAgentTitleRestore = (agentKind != .shell && agentTitle == nil)
        guard titleChanged || needsAgentTitleRestore else { return .noChange }
        oscTitle = trimmed

        var changed = (titleChanged && agentKind == .shell && allowShellProgramsToSetTitle)

        if agentKind != .shell {
            if let nextAgentTitle = AgentStatusTelemetry.sanitizedAgentTitle(trimmed, agentKind: agentKind),
               agentTitle != nextAgentTitle
            {
                agentTitle = nextAgentTitle
                changed = true
            }
        }

        guard titleChanged, !hasProgressOwnership, (agentKind != .shell || hasTrackedAgent) else {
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

        // Avoid promoting a bare filesystem path emitted by the shell prompt before agent startup.
        if latestOsc.hasPrefix("/") || latestOsc.hasPrefix("~/") || latestOsc == "~" {
            return .noChange
        }

        var changed = false
        if let cleaned = AgentStatusTelemetry.sanitizedAgentTitle(latestOsc, agentKind: detectedAgent) {
            agentTitle = cleaned
            changed = true
        }

        guard !hasProgressOwnership else {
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
            shouldStopScreenTurnMonitor: result.shouldStopScreenTurnMonitor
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

        if agentKind != .shell || hasTrackedAgent {
            let previousNotification = latestNotification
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
            if inferred == .idle {
                hasCompletedTurn = true
            }
            // Emit the desktop notification banner on genuine state transitions OR when a distinct
            // waiting/completion message arrives while unfocused (e.g. a second approval prompt or
            // an OSC 9 completion arriving milliseconds after a title spinner already flipped idle).
            let distinctUnfocusedMessage = isUnfocused && summary != previousNotification
            let warrantsBanner: Bool = if result.notificationTrigger != nil {
                true
            } else if distinctUnfocusedMessage && inferred == .waitingInput && notifyWhenWaitingInput {
                true
            } else if distinctUnfocusedMessage && inferred == .idle && notifyWhenCompleted && !hasUnreadNotification {
                true
            } else {
                false
            }
            var changed = result.changed
            var shouldRequestAttention = result.shouldRequestUserAttention
            if warrantsBanner && isUnfocused {
                if !hasUnreadNotification {
                    hasUnreadNotification = true
                    changed = true
                }
                if inferred == .waitingInput && !isAppActive {
                    shouldRequestAttention = true
                }
            }
            let trigger: AgentNotificationTrigger? = warrantsBanner
                ? .desktopNotification(title: title, body: body)
                : nil
            return AgentStatusTransitionOutcome(
                changed: changed,
                shouldRequestUserAttention: shouldRequestAttention,
                notificationTrigger: trigger,
                shouldClearDeliveredNotification: result.shouldClearDeliveredNotification,
                shouldStopScreenTurnMonitor: result.shouldStopScreenTurnMonitor
            )
        }

        // Plain shell OSC 9 / 777 notification: respect user notification toggles before
        // lighting unread badges or emitting alerts.
        var changed = false
        if isUnfocused, latestNotification != summary {
            latestNotification = summary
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
            if trigger != nil && !hasUnreadNotification {
                hasUnreadNotification = true
                changed = true
            }
        }
        return AgentStatusTransitionOutcome(
            changed: changed,
            shouldRequestUserAttention: shouldRequestAttention,
            notificationTrigger: trigger
        )
    }

    /// Fuses lower-priority telemetry (JSONL log status, visible screen tail, bell fallback,
    /// or user prompt submission) when OSC 9;4 does not own the session.
    /// Respects `.titleSpinner` ownership for `.idle` transitions while still allowing
    /// `.waitingInput` escalation (e.g. permission prompt appearing mid-spinner).
    public mutating func applyTelemetryStatus(
        _ nextStatus: AgentStatus,
        notification: String?,
        markUnreadWhenUnfocused: Bool,
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) -> AgentStatusTransitionOutcome {
        guard !hasProgressOwnership else { return .noChange }
        if authority == .titleSpinner && nextStatus == .idle {
            return .noChange
        }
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
            // Only an already-waiting tab keeps its earlier, more specific message; a message left
            // over from another state (e.g. "Task complete") would describe the wrong thing.
            let ongoingNote = wasWaiting ? latestNotification : nil
            let resolvedNote = nonEmptyNote ?? ongoingNote ?? Self.defaultWaitingNote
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
            if wasRunning && markUnreadWhenUnfocused && agentKind != .shell {
                if !hasCompletedTurn {
                    hasCompletedTurn = true
                    changed = true
                }
            }
            if let nonEmptyNote {
                if latestNotification != nonEmptyNote {
                    latestNotification = nonEmptyNote
                    changed = true
                }
            } else if wasWaiting || latestNotification == Self.defaultWaitingNote {
                if latestNotification != nil {
                    latestNotification = nil
                    changed = true
                }
            }

            // Honor `markUnreadWhenUnfocused` so user-cancelled turns (Esc / Ctrl+C) never fire
            // a false "Task finished" alert.
            let shouldNotifyCompletion = wasRunning
                && markUnreadWhenUnfocused
                && agentKind != .shell
                && notifyWhenCompleted
                && isUnfocused
            if shouldNotifyCompletion {
                notificationTrigger = .completed(message: nonEmptyNote)
                if !hasUnreadNotification {
                    hasUnreadNotification = true
                    changed = true
                }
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
            shouldStopScreenTurnMonitor: shouldStopTracking
        )
    }
}

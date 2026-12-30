import Foundation
import GhosttyTerminal

/// The terminal signal currently speaking for the agent, strongest last.
public enum SignalAuthority: Int, Comparable, Equatable, Sendable {
    case none = 0
    case titleSpinner = 1
    case progressOSC94 = 2

    public static func < (lhs: SignalAuthority, rhs: SignalAuthority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Where a status passed to `applyTelemetry` came from.
public enum TelemetrySource: Equatable, Sendable {
    /// The agent's session log, which records when turns start and end but not approval prompts.
    case log
    /// Screen text, the bell, or a prompt the user just submitted: timely, but easily misread.
    case inferred
}

/// Whether the agent's log last described a turn in progress or a finished one.
public enum LoggedTurn: Equatable, Sendable {
    case open
    case finished
    /// The last request failed. Only the screen tells whether the agent is retrying it.
    case failed
    /// The last request failed and the agent gave up.
    case stoppedOnError
}

/// Whether the user can see the tab right now, and what they asked to be told about while they cannot.
public struct AttentionContext: Equatable, Sendable {
    public let isTabSelected: Bool
    public let isAppActive: Bool
    public let notifyWhenWaitingInput: Bool
    public let notifyWhenCompleted: Bool

    public init(
        isTabSelected: Bool,
        isAppActive: Bool,
        notifyWhenWaitingInput: Bool,
        notifyWhenCompleted: Bool = false
    ) {
        self.isTabSelected = isTabSelected
        self.isAppActive = isAppActive
        self.notifyWhenWaitingInput = notifyWhenWaitingInput
        self.notifyWhenCompleted = notifyWhenCompleted
    }

    public var isViewedByUser: Bool {
        isTabSelected && isAppActive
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

/// Why a session entered or reported `.idle`.
public enum IdleReason: Equatable, Sendable {
    /// Normal completion of a running turn (marks `hasCompletedTurn` and may alert when unfocused).
    case completed
    /// Main agent's turn yielded while background scripts or subagents are still running.
    /// Transitions cleanly out of `.running` without marking green completed or firing completion alerts.
    case waitingInBackground
    /// Turn was interrupted or aborted (Esc / Ctrl+C / aborted stop reason); never marks completed or alerts.
    case cancelled
    /// Restore the last known result from history without alerting.
    case replayed(completed: Bool)
    /// The log reported a failed request, which ends the turn unless the screen shows a retry.
    case requestFailed
    /// The turn ended on a failed request. The user has to step in.
    case stoppedOnError
}

/// Explicit status transition signal consumed by `AgentSessionStateMachine`.
public enum StatusSignal: Equatable, Sendable {
    case running
    case waitingInput
    case idle(IdleReason)

    public init(_ status: AgentStatus, idleReason: IdleReason = .completed) {
        self = switch status {
        case .running: .running
        case .waitingInput: .waitingInput
        case .idle: .idle(idleReason)
        }
    }

    public var status: AgentStatus {
        switch self {
        case .running: .running
        case .waitingInput: .waitingInput
        case .idle: .idle
        }
    }
}

/// Pure, syscall-free state-fusion reducer for one terminal/agent tab.
///
/// Unifies OSC 9;4 progress reports, OSC 0/2 window titles, OSC 9/777 desktop notifications,
/// log-inferred statuses, and visible screen-tail fallbacks under a single status transition
/// reducer and explicit `SignalAuthority` without modifying external agents.
public struct AgentSessionStateMachine: Equatable, Sendable {
    private static let defaultWaitingNote = "Waiting for input"
    static let stoppedOnErrorNote = "Stopped on an error"

    public private(set) var agentKind: AgentKind
    public private(set) var status: AgentStatus
    public private(set) var authority: SignalAuthority
    /// `nil` when there is no log, or when the user has since done something it may not reflect yet.
    public private(set) var loggedTurn: LoggedTurn?
    public private(set) var oscTitle: String?
    public private(set) var agentTitle: String?
    public private(set) var titleBeforeLastCommand: String?
    public private(set) var latestNotification: String?
    public private(set) var hasUnreadNotification: Bool
    public private(set) var hasCompletedTurn: Bool
    /// `true` when the latest OSC 0/2 title carried an attention marker (e.g. Agy `⚑ 1 needs you`).
    /// Used so clearing `⚑` back to a plain title exits `.waitingInput` immediately.
    public private(set) var hasTitleAttention: Bool
    /// `true` when the current `.waitingInput` came explicitly from the session log (`ask_question`),
    /// so unrelated screen output does not override it.
    public private(set) var isWaitingFromLog: Bool
    /// Set on Esc / Ctrl+C so an immediately following inferred `.idle` is treated as `.cancelled`.
    private var pendingUserInterruption: Bool

    public init(agentKind: AgentKind = .shell, status: AgentStatus = .idle) {
        self.agentKind = agentKind
        self.status = status
        self.authority = .none
        self.loggedTurn = nil
        self.oscTitle = nil
        self.agentTitle = nil
        self.titleBeforeLastCommand = nil
        self.latestNotification = nil
        self.hasUnreadNotification = false
        self.hasCompletedTurn = false
        self.hasTitleAttention = false
        self.isWaitingFromLog = false
        self.pendingUserInterruption = false
    }

    public var hasProgressOwnership: Bool {
        authority >= .progressOSC94
    }

    /// Whether something other than the log may currently declare the turn over.
    public var canInferTurnEnd: Bool {
        accepts(.idle, from: .inferred) && (loggedTurn != .failed || pendingUserInterruption)
    }

    /// The log decides when a turn starts and ends. Within a turn, inferred signals may only tell
    /// working from waiting, because approval prompts never reach the log. A title spinner rules
    /// out `.idle` from either source, and an OSC 9;4 report overrides both.
    private func accepts(_ nextStatus: AgentStatus, from source: TelemetrySource) -> Bool {
        switch authority {
        case .progressOSC94:
            return false
        case .titleSpinner where nextStatus == .idle:
            return false
        case .titleSpinner, .none:
            break
        }
        guard source == .inferred else { return true }
        switch (loggedTurn, nextStatus) {
        case (.open, .idle):
            return false
        case (.finished, .running), (.stoppedOnError, .running):
            // Working text left on screen, unless a prompt that appeared since was just answered.
            return status == .waitingInput
        default:
            return true
        }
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

    /// A submitted prompt may start a turn before the log mentions it.
    public mutating func noteUserSubmission() {
        pendingUserInterruption = false
        isWaitingFromLog = false
        if loggedTurn != .open {
            loggedTurn = nil
        }
    }

    /// Esc or Ctrl+C may end a turn without the log ever saying so, and never counts as completion.
    public mutating func noteUserInterruption() {
        pendingUserInterruption = true
        isWaitingFromLog = false
        if loggedTurn == .open {
            loggedTurn = nil
        }
    }

    /// Stops trusting what the log last said, because it is no longer being read or went silent.
    public mutating func forgetLoggedTurn() {
        loggedTurn = nil
        isWaitingFromLog = false
    }

    /// Clears signal ownership and turn history, so an agent that was just identified starts fresh.
    public mutating func resetRunTelemetry() {
        authority = .none
        loggedTurn = nil
        hasCompletedTurn = false
        hasTitleAttention = false
        isWaitingFromLog = false
        pendingUserInterruption = false
    }

    /// Drops what the previous agent left behind when another process takes its place.
    ///
    /// `.running` is kept because the new agent may have reported it before its process was
    /// identified. A pending request is not: it belonged to the agent that is gone, and a prompt
    /// that is still on screen is picked up again by the next screen read.
    public mutating func replaceAgent() {
        resetRunTelemetry()
        agentTitle = nil
        latestNotification = nil
        hasUnreadNotification = false
        if status == .waitingInput {
            status = .idle
        }
    }

    /// Clears conversation-scoped state when the same agent PID explicitly switches from
    /// conversation A to conversation B (e.g. `/clear` or `/resume`), preventing A's derived
    /// title, signal authority, completion mark, unread alerts, or waiting status from leaking
    /// onto B while preserving `agentKind` and preventing A's stale `oscTitle` from being
    /// re-promoted as B's title.
    public mutating func switchConversation() {
        resetRunTelemetry()
        titleBeforeLastCommand = oscTitle
        agentTitle = nil
        latestNotification = nil
        hasUnreadNotification = false
        status = .idle
    }

    /// Updates `agentTitle` from a transcript or sidecar metadata store (e.g. Agy
    /// `conversation_summaries.db`, Claude `custom-title`, Pi `session_info`). A replayed title never
    /// replaces one the terminal has already set.
    @discardableResult
    public mutating func applyLogTitle(
        _ rawTitle: String,
        isInitialReplay: Bool
    ) -> Bool {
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
        var changed = hasCompletedTurn
        resetRunTelemetry()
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

    /// Fuses an OSC 9;4 progress report. Strictly ignored when `agentKind == .shell`
    /// so plain shell commands (`brew`, `cargo`) never pollute shell status or block
    /// telemetry for a coding agent launched later in the same tab.
    ///
    /// Releases `.progressOSC94` authority back to `.none` on `.remove` so a single progress
    /// burst from a sub-tool never permanently disables title/log/screen telemetry afterward.
    /// A `.remove` with no progress to end is ignored rather than overriding another signal.
    public mutating func applyProgressReport(
        state: TerminalProgressState,
        context: AttentionContext,
        suppressCompletion: Bool = false
    ) -> AgentStatusTransitionOutcome {
        guard agentKind != .shell else { return .noChange }

        if state == .remove {
            guard hasProgressOwnership else { return .noChange }
            authority = .none
        } else if authority < .progressOSC94 {
            authority = .progressOSC94
        }
        hasTitleAttention = false

        let nextStatus = AgentStatusTelemetry.status(forProgressState: state)
        let signal = resolveSignal(for: nextStatus, suppressCompletion: suppressCompletion)
        let note: String? = (state == .error) ? "Agent reported an error" : endNote(for: nextStatus)
        let result = transitionStatus(
            to: signal,
            notification: note,
            context: context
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
        context: AttentionContext,
        suppressCompletion: Bool = false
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

        guard titleChanged, !hasProgressOwnership, agentKind != .shell else {
            return AgentStatusTransitionOutcome(changed: changed)
        }

        return applyTitleTelemetry(
            trimmed,
            context: context,
            priorChanged: changed,
            suppressCompletion: suppressCompletion
        )
    }

    /// Promotes a live OSC title emitted right before `libproc` attached into `agentTitle`
    /// and runs initial title telemetry without clobbering higher-authority signals.
    public mutating func promoteInitialOSCTitleIfNeeded(
        for detectedAgent: AgentKind,
        context: AttentionContext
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
            context: context,
            priorChanged: changed
        )
    }

    /// Updates only `oscTitle` and sanitized `agentTitle` without changing status (used while
    /// debouncing a transient `⚑` attention title so auto-approved edits do not flash red).
    @discardableResult
    public mutating func applyTitleMetadataOnly(
        _ rawTitle: String,
        allowShellProgramsToSetTitle: Bool
    ) -> Bool {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let titleChanged = (oscTitle != trimmed)
        let needsAgentTitleRestore = (agentKind != .shell && agentTitle == nil)
        guard titleChanged || needsAgentTitleRestore else { return false }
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
        return changed
    }

    /// Commits a previously debounced OSC 0/2 attention title (`⚑ 1 needs you`) after it survived
    /// the debounce window without being auto-cleared.
    public mutating func applyDeferredTitleAttention(
        context: AttentionContext
    ) -> AgentStatusTransitionOutcome {
        guard agentKind != .shell, !hasProgressOwnership else { return .noChange }
        if authority == .titleSpinner {
            authority = .none
        }
        hasTitleAttention = true
        return transitionStatus(
            to: .waitingInput,
            notification: nil,
            context: context
        )
    }

    private mutating func applyTitleTelemetry(
        _ title: String,
        context: AttentionContext,
        priorChanged: Bool,
        suppressCompletion: Bool = false
    ) -> AgentStatusTransitionOutcome {
        let signal = AgentStatusTelemetry.classifyTitle(
            title,
            previouslyHadSpinner: authority == .titleSpinner,
            previouslyHadAttention: hasTitleAttention
        )
        if signal.hasActiveSpinner {
            if authority < .titleSpinner {
                authority = .titleSpinner
            }
        } else if authority == .titleSpinner {
            authority = .none
        }
        hasTitleAttention = signal.hasAttentionMarker

        if signal.clearedAttention, signal.status == nil {
            guard status == .waitingInput, loggedTurn != .stoppedOnError, !isWaitingFromLog else {
                return AgentStatusTransitionOutcome(changed: priorChanged)
            }
            let recovered: StatusSignal = (loggedTurn == .open) ? .running : .idle(.cancelled)
            let result = transitionStatus(
                to: recovered,
                notification: nil,
                context: context
            )
            return AgentStatusTransitionOutcome(
                changed: priorChanged || result.changed,
                shouldRequestUserAttention: result.shouldRequestUserAttention,
                notificationTrigger: result.notificationTrigger,
                shouldClearDeliveredNotification: result.shouldClearDeliveredNotification,
                shouldStopScreenTurnMonitor: result.shouldStopScreenTurnMonitor
            )
        }

        guard let nextStatus = signal.status else {
            return AgentStatusTransitionOutcome(changed: priorChanged)
        }

        let result = transitionStatus(
            to: resolveSignal(for: nextStatus, suppressCompletion: suppressCompletion),
            notification: endNote(for: nextStatus),
            context: context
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
        context: AttentionContext
    ) -> AgentStatusTransitionOutcome {
        let isUnfocused = !context.isViewedByUser
        let inferred = AgentStatusTelemetry.classifyNotification(title: title, body: body)

        if agentKind != .shell {
            let wasWaiting = (status == .waitingInput)
            let previousNotification = latestNotification
            let result = transitionStatus(
                to: StatusSignal(inferred),
                notification: summary,
                context: context
            )
            var changed = result.changed
            if inferred == .idle && !hasCompletedTurn {
                hasCompletedTurn = true
                changed = true
            }
            // Emit the desktop notification banner on genuine state transitions OR when a distinct
            // waiting/completion message arrives while unfocused (including a genuine completion
            // replacing an earlier waiting approval without being swallowed by the old unread).
            let distinctUnfocusedMessage = isUnfocused && summary != previousNotification
            let warrantsBanner: Bool = if result.notificationTrigger != nil {
                true
            } else if distinctUnfocusedMessage && inferred == .waitingInput && context.notifyWhenWaitingInput {
                true
            } else if distinctUnfocusedMessage && inferred == .idle && context.notifyWhenCompleted
                && (wasWaiting || !hasUnreadNotification)
            {
                true
            } else {
                false
            }
            var shouldRequestAttention = result.shouldRequestUserAttention
            var shouldClearDelivered = result.shouldClearDeliveredNotification
            if warrantsBanner && isUnfocused {
                if !hasUnreadNotification {
                    hasUnreadNotification = true
                    changed = true
                }
                if inferred == .waitingInput && !context.isAppActive {
                    shouldRequestAttention = true
                }
            } else if wasWaiting && inferred == .idle {
                // Waiting resolved into completion while completion alerts are disabled: drop old waiting unread/banner.
                if hasUnreadNotification {
                    hasUnreadNotification = false
                    changed = true
                }
                shouldClearDelivered = true
            }
            let trigger: AgentNotificationTrigger? = warrantsBanner
                ? .desktopNotification(title: title, body: body)
                : nil
            return AgentStatusTransitionOutcome(
                changed: changed,
                shouldRequestUserAttention: shouldRequestAttention,
                notificationTrigger: trigger,
                shouldClearDeliveredNotification: shouldClearDelivered,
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
            if inferred == .waitingInput && context.notifyWhenWaitingInput {
                trigger = .desktopNotification(title: title, body: body)
                shouldRequestAttention = !context.isAppActive
            } else if inferred == .idle && context.notifyWhenCompleted {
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

    /// Fuses an explicit status signal from the session log or inferred from screen, bell, or keyboard.
    /// `accepts(_:from:)` holds the rule for which source wins.
    public mutating func applyTelemetry(
        _ rawSignal: StatusSignal,
        from source: TelemetrySource = .inferred,
        notification: String? = nil,
        context: AttentionContext
    ) -> AgentStatusTransitionOutcome {
        if case let .idle(.replayed(completed)) = rawSignal {
            guard agentKind != .shell, status == .idle, loggedTurn == nil,
                  hasCompletedTurn != completed else { return .noChange }
            hasCompletedTurn = completed
            return AgentStatusTransitionOutcome(changed: true)
        }

        // Remembered even when a stronger signal wins, so the screen cannot contradict it later.
        if source == .log {
            loggedTurn = switch rawSignal {
            case .running, .waitingInput: .open
            case .idle(.requestFailed): .failed
            case .idle(.stoppedOnError): .stoppedOnError
            case .idle: .finished
            }
            isWaitingFromLog = (rawSignal == .waitingInput)
        }
        if rawSignal == .idle(.requestFailed) {
            // A fast failure may be the first live event, even before a spinner appears.
            guard status == .idle, accepts(.running, from: source) else { return .noChange }
            return transitionStatus(to: .running, notification: nil, context: context)
        }
        guard accepts(rawSignal.status, from: source) else { return .noChange }
        if rawSignal == .idle(.stoppedOnError) {
            return transitionStatus(to: .waitingInput, notification: Self.stoppedOnErrorNote, context: context)
        }

        let resolvedSignal: StatusSignal = if rawSignal == .idle(.completed), pendingUserInterruption, source != .log {
            .idle(.cancelled)
        } else {
            rawSignal
        }

        return transitionStatus(
            to: resolvedSignal,
            notification: notification,
            context: context
        )
    }

    // MARK: - Single Unified Status Transition Reducer

    private func resolveSignal(for nextStatus: AgentStatus, suppressCompletion: Bool = false) -> StatusSignal {
        if endNote(for: nextStatus) != nil { return .waitingInput }
        if nextStatus == .idle {
            if pendingUserInterruption { return .idle(.cancelled) }
            if suppressCompletion { return .idle(.waitingInBackground) }
            return .idle(.completed)
        }
        return StatusSignal(nextStatus)
    }

    /// What to say when a spinner or progress bar goes away after the log told of an error.
    private func endNote(for nextStatus: AgentStatus) -> String? {
        nextStatus == .idle && status != .idle && loggedTurn == .stoppedOnError ? Self.stoppedOnErrorNote : nil
    }

    private mutating func transitionStatus(
        to signal: StatusSignal,
        notification: String?,
        context: AttentionContext
    ) -> AgentStatusTransitionOutcome {
        let isUnfocused = !context.isViewedByUser
        var changed = false
        var shouldRequestAttention = false
        var notificationTrigger: AgentNotificationTrigger?
        var shouldClearDelivered = false
        var shouldStopTracking = false
        let nonEmptyNote = (notification?.isEmpty == false) ? notification : nil

        if hasCompletedTurn, signal != .idle(.completed) {
            hasCompletedTurn = false
            changed = true
        }
        switch signal {
        case .running:
            pendingUserInterruption = false
            hasTitleAttention = false
            isWaitingFromLog = false
            shouldClearDelivered = true
            if status != .running {
                status = .running
                changed = true
            }
            if hasUnreadNotification {
                hasUnreadNotification = false
                changed = true
            }
            if latestNotification != nonEmptyNote {
                latestNotification = nonEmptyNote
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
            if isUnfocused && !hasUnreadNotification {
                hasUnreadNotification = true
                changed = true
            }
            if !wasWaiting && context.notifyWhenWaitingInput && isUnfocused {
                notificationTrigger = .waitingInput(message: resolvedNote)
                shouldRequestAttention = !context.isAppActive
            }

        case let .idle(reason):
            pendingUserInterruption = false
            hasTitleAttention = false
            isWaitingFromLog = false
            shouldStopTracking = true
            let wasRunning = (status == .running)
            let wasWaiting = (status == .waitingInput)
            let completesTurn = wasRunning && reason == .completed && agentKind != .shell

            if status != .idle {
                status = .idle
                changed = true
            }
            if completesTurn && !hasCompletedTurn {
                hasCompletedTurn = true
                changed = true
            }

            let dismissedWaiting = wasWaiting && nonEmptyNote == nil
            let cancelledUnread = reason == .cancelled && hasUnreadNotification
            if let nonEmptyNote {
                if latestNotification != nonEmptyNote {
                    latestNotification = nonEmptyNote
                    changed = true
                }
            } else if dismissedWaiting || cancelledUnread || latestNotification == Self.defaultWaitingNote {
                if latestNotification != nil {
                    latestNotification = nil
                    changed = true
                }
            }

            if completesTurn && context.notifyWhenCompleted && isUnfocused {
                notificationTrigger = .completed(message: nonEmptyNote)
                if !hasUnreadNotification {
                    hasUnreadNotification = true
                    changed = true
                }
            } else if dismissedWaiting || cancelledUnread {
                // Waiting was dismissed or turn was cancelled: clear old unread and main banner.
                if hasUnreadNotification {
                    hasUnreadNotification = false
                    changed = true
                }
                shouldClearDelivered = true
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

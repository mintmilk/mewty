import AppKit
import Darwin
import Foundation
import GhosttyTerminal

/// Coordinates one `MewtyTerminalView` (`libghostty` `.exec` surface), delegating launch config,
/// status state-fusion, prompt history / L1 subagent scrollback navigation, and host UI presentation.
@MainActor
public final class TerminalSession: TabSessionProviding {
    private static let exitDiscoverySuppressionSeconds: TimeInterval = 3.0
    private static let earlyProgressPromotionWindow: Duration = .seconds(2)
    static let defaultTitleAttentionDebounce: Duration = .milliseconds(400)

    public let id: UUID
    public let terminalView: MewtyTerminalView
    public let subagentTracker: SubagentTracker
    public let logFollower: AgentLogFollower

    public var isTabSelected: Bool = false
    public private(set) var hasExited: Bool = false

    public var onChange: ((any TabSessionProviding) -> Void)?
    public var onExited: ((any TabSessionProviding) -> Void)?
    public weak var presenter: (any TerminalSessionPresenter)?
    public var claimedTranscriptPathsProvider: ((UUID) -> Set<String>)?

    public var trackedAgentPID: pid_t? { run.pid }
    public var sessionID: String? { run.sessionID }
    public var transcriptPath: String? { run.transcriptPath }
    public var isResumingSession: Bool { run.isResuming }

    public var workingDirectory: String { location.directory }
    public var projectName: String { location.projectName }
    public var gitBranch: String? { location.gitBranch }

    public var agentKind: AgentKind { stateMachine.agentKind }
    public private(set) var sshConnection: SSHConnectionInfo?
    public var status: AgentStatus { stateMachine.status }
    public var oscTitle: String? { stateMachine.oscTitle }
    public var agentTitle: String? { stateMachine.agentTitle }
    public var latestNotification: String? { stateMachine.latestNotification }
    public var hasUnreadNotification: Bool { stateMachine.hasUnreadNotification }
    public var hasCompletedTurn: Bool { stateMachine.hasCompletedTurn }
    public var promptHistory: [PromptHistoryEntry] { promptController.entries }
    public var subagents: [SubagentNode] { subagentTracker.nodes }
    public private(set) var activeBackgroundTasks: [BackgroundTaskInfo] = []

    var hasActiveBackgroundWork: Bool {
        !activeBackgroundTasks.isEmpty || subagentTracker.nodes.contains(where: \.isActive)
    }

    /// When transcript tracking is active for a coding agent with a log adapter, the session log
    /// is the sole authority for turn completion and completion notifications — screen heuristics
    /// must never overrule the log or emit completion alerts.
    private var usesLogForCompletionAuthority: Bool {
        settings.values.autoDiscoverTranscriptPrompts
            && AgentLogAdapterRegistry.adapter(for: agentKind) != nil
    }

    /// `true` once transcript tracking is enabled AND the session's transcript file is actively
    /// tailed via `kqueue`, so new turns arrive authoritatively from the log without guessing from
    /// Return keypresses inside TUI overlays/menus.
    private var hasAuthoritativeAttachedLog: Bool {
        usesLogForCompletionAuthority && logFollower.transcriptPath != nil
    }

    /// Screen monitoring mode needed while `.running`:
    /// - Retryable failures (`loggedTurn == .failed`) or turns without an open log need periodic
    ///   confirmation so the screen can detect when retries stop or an unlogged turn ends.
    /// - Attached Agy logs deliver turn start/end, `ask_question`, and background tasks over
    ///   `kqueue` while approvals arrive via OSC 0/2 (`⚑`) and BEL, so no screen read is needed.
    /// - Other logged turns (e.g. Claude) only run a single debounced approval check after output
    ///   settles — zero periodic heartbeat loop during silent thinking.
    var screenMonitorModeWhileRunning: ScreenTurnMonitor.Mode? {
        guard isScreenWorthReading else { return nil }
        if stateMachine.loggedTurn == .failed {
            return .periodic
        }
        if stateMachine.loggedTurn == .open {
            if agentKind == .agy && hasAuthoritativeAttachedLog {
                return nil
            }
            return .singleSettledCheck
        }
        return .periodic
    }

    public var isSubagentTreeExpanded: Bool {
        get { subagentTracker.isExpanded }
        set { setSubagentTreeExpanded(newValue, notify: true) }
    }

    public var foregroundPID: pid_t? {
        terminalView.foregroundPid
    }

    public var ttyName: String? {
        terminalView.ttyName
    }

    private let launchAgentKind: AgentKind
    let settings: MewtySettings
    private let isAppActiveProvider: @MainActor () -> Bool
    private let screenTextProvider: (@MainActor () -> String?)?
    private let sessionCreatedAt: Date
    private let exitWatcher = ProcessExitWatcher()
    private let sshExitWatcher = ProcessExitWatcher()
    private var trackedSSHPID: pid_t?
    private var trackedSSHForegroundPGID: pid_t?
    private var sessionRecordWatcher: SessionRecordWatcher?
    private(set) var watchedSessionRecordPath: String?
    let promptController = PromptHistoryController()
    let location: TabLocation
    let alerts: TabAlerts
    var stateMachine: AgentSessionStateMachine
    private var run = AgentRun()

    private(set) weak var attachedSurface: TerminalSurface?
    var lastScrollbar: TerminalScrollbar?
    private var titleOverride: String?
    private var pendingCommandFinishedReset = false
    /// Logs this tab has moved on from (forbidden for heuristic guessing, recoverable by exact ID).
    private var retiredTranscriptPaths: Set<String> = []
    private var pendingEarlyProgress: (state: TerminalProgressState, at: ContinuousClock.Instant)?
    /// Monotonic epoch incremented on process/conversation resets so stale in-flight probes are rejected.
    private(set) var probeEpoch: UInt64 = 0

    private struct PendingLogBatch {
        let origin: LogEventOrigin
        var changed = false
        var subagentsChanged = false
        var statusOutcome: AgentStatusTransitionOutcome?
        var clearMainBanner = false
    }

    private var activeLogBatch: PendingLogBatch?

    let inspections = RetrySchedule()
    let screenMonitor = ScreenTurnMonitor()
    var titleAttentionDebounceDuration: Duration = TerminalSession.defaultTitleAttentionDebounce
    private var pendingTitleAttentionTask: Task<Void, Never>?

    var attention: AttentionContext {
        AttentionContext(
            isTabSelected: isTabSelected && (presenter?.isTerminalWindowFocused ?? true),
            isAppActive: isAppActiveProvider(),
            notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
            notifyWhenCompleted: settings.values.notifyWhenCompleted
        )
    }

    private var isMissingTranscript: Bool {
        run.transcriptPath == nil && logFollower.transcriptPath == nil
    }

    public var resolvedWorkingDirectory: String {
        location.current(foregroundPID: foregroundPID)
    }

    public var customTitle: String? {
        guard let titleOverride, !titleOverride.isEmpty else { return nil }
        return titleOverride
    }

    public func setCustomTitle(_ title: String?) {
        let resolved = StringSanitizers.sanitizedSingleLineName(title)
        guard titleOverride != resolved else { return }
        titleOverride = resolved
        if !hasExited {
            onChange?(self)
        }
    }

    public var displayTitle: String {
        if let titleOverride, !titleOverride.isEmpty {
            return titleOverride
        }
        if agentKind != .shell, let agentTitle, !agentTitle.isEmpty {
            return agentTitle
        }
        if agentKind == .shell, let sshConnection {
            return sshConnection.host
        }
        if agentKind == .shell,
           settings.values.allowProgramsToSetTitle,
           let oscTitle, !oscTitle.isEmpty
        {
            return oscTitle
        }
        if agentKind != .shell {
            return "\(projectName) · \(agentKind.displayName)"
        }
        return PathUtils.directoryDisplayName(workingDirectory)
    }

    /// `true` while an active SSH session still owns the controlling foreground process group.
    /// Avoids re-scanning `libproc` on remote keystrokes/OSC signals while immediately noticing
    /// `~^Z` suspension back to the local shell (whose PGID differs).
    var isForegroundStillInTrackedSSH: Bool {
        guard sshConnection != nil,
              let trackedPGID = trackedSSHForegroundPGID,
              let currentPGID = foregroundPID
        else { return false }
        return currentPGID == trackedPGID
    }

    public init(
        id: UUID = UUID(),
        profile: TabLaunchProfile = .shell(),
        runtime: GhosttyRuntime = .shared,
        settings: MewtySettings = .shared,
        presenter: (any TerminalSessionPresenter)? = nil,
        claimedTranscriptPathsProvider: ((UUID) -> Set<String>)? = nil,
        isAppActiveProvider: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? false },
        screenTextProvider: (@MainActor () -> String?)? = nil
    ) {
        self.id = id
        self.settings = settings
        self.isAppActiveProvider = isAppActiveProvider
        self.screenTextProvider = screenTextProvider
        self.presenter = presenter
        self.claimedTranscriptPathsProvider = claimedTranscriptPathsProvider
        self.sessionCreatedAt = Date()

        let launchCwd = TerminalLaunchConfiguration.resolveInitialDirectory(profile.workingDirectory)
        self.location = TabLocation(directory: launchCwd)
        self.alerts = TabAlerts(settings: settings)
        self.launchAgentKind = profile.agentKind
        self.subagentTracker = SubagentTracker()
        self.logFollower = AgentLogFollower(subagents: subagentTracker)
        self.stateMachine = AgentSessionStateMachine(agentKind: profile.agentKind, status: .idle)
        self.titleOverride = StringSanitizers.sanitizedSingleLineName(profile.titleOverride)

        let view = MewtyTerminalView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        self.terminalView = view

        view.delegate = self
        view.onWillSubmitReturnKey = { [weak self] in
            self?.handleWillSubmitReturnKey()
        }
        view.onSubmitReturnKey = { [weak self] in
            self?.handleSubmitReturnKey()
        }
        view.onPostKeyDown = { [weak self] event in
            self?.handlePostKeyDown(event)
        }

        screenMonitor.host = self
        alerts.session = self
        location.onChange = { [weak self] in
            guard let self else { return }
            self.onChange?(self)
        }
        subagentTracker.onChange = { [weak self] in
            self?.handleSubagentsChanged()
        }
        logFollower.onReceiveBatch = { [weak self] origin, apply in
            self?.performLogBatch(origin: origin, apply: apply)
        }
        logFollower.onPrompts = { [weak self] entries in
            guard let self, !self.hasExited else { return }
            if self.activeLogBatch?.origin != .initialReplay {
                self.run.mayBeSwitchingConversation = false
            }
            if self.mergePromptEntries(entries) {
                self.recordBatchOrEmitChange()
            }
        }
        logFollower.onBackgroundTasks = { [weak self] events, _ in
            guard let self, !self.hasExited else { return }
            if self.applyBackgroundTaskEvents(events) {
                self.recordBatchOrEmitChange()
            }
        }
        logFollower.onStatus = { [weak self] rawSignal in
            guard let self, !self.hasExited, self.agentKind != .shell else { return }
            if self.activeLogBatch?.origin != .initialReplay {
                self.run.lastLogStatusAt = .now
            }
            if rawSignal != .waitingInput {
                self.cancelPendingTitleAttention()
            }
            let signal = self.resolveBackgroundAwareLogSignal(rawSignal)
            let outcome = self.stateMachine.applyTelemetry(signal, from: .log, context: self.attention)
            if self.activeLogBatch != nil {
                if outcome.shouldClearDeliveredNotification { self.activeLogBatch?.clearMainBanner = true }
                if outcome.changed {
                    self.activeLogBatch?.changed = true
                    self.activeLogBatch?.statusOutcome = outcome
                }
            } else {
                self.handleTransitionOutcome(outcome, notifyChange: true)
                if self.status == .running {
                    if let mode = self.screenMonitorModeWhileRunning {
                        self.screenMonitor.start(afterMs: 900, mode: mode)
                    } else {
                        self.screenMonitor.stop()
                    }
                }
            }
        }
        logFollower.onTitle = { [weak self] title, origin in
            guard let self, !self.hasExited, self.agentKind != .shell else { return }
            if self.stateMachine.applyLogTitle(title, isInitialReplay: origin == .initialReplay) {
                self.recordBatchOrEmitChange()
            }
        }

        let initialSettings = settings.values
        view.configuration = TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: launchCwd,
            envVars: TerminalLaunchConfiguration.surfaceEnvironment(settings: initialSettings),
            command: TerminalLaunchConfiguration.resolvedLaunchCommand(
                profile: profile,
                settings: initialSettings
            )
        )
        view.controller = runtime.controller

        location.refresh()
    }

    // MARK: - Lifecycle & Teardown

    public func terminate() {
        guard !hasExited else { return }
        cleanupResources()
    }

    private func cleanupResources() {
        hasExited = true
        cancelPendingTitleAttention()
        alerts.reset()
        presenter?.sessionDidTerminate(self)
        cancelPendingInspections()
        location.cancelRefresh()
        promptController.cancelTasks()
        exitWatcher.stop()
        sshExitWatcher.stop()
        trackedSSHPID = nil
        trackedSSHForegroundPGID = nil
        stopSessionRecordWatcher()
        logFollower.stop()
        attachedSurface = nil
        terminalView.onWillSubmitReturnKey = nil
        terminalView.onSubmitReturnKey = nil
        terminalView.onPostKeyDown = nil
        terminalView.setSurfaceVisible(false)
        terminalView.delegate = nil
        terminalView.controller = nil
    }

    public func syncTranscriptDiscoverySetting() {
        _ = syncTranscriptDiscoverySetting(notify: true)
    }

    @discardableResult
    func syncTranscriptDiscoverySetting(notify: Bool) -> Bool {
        guard !hasExited else { return false }
        if !settings.values.autoDiscoverTranscriptPrompts {
            probeEpoch &+= 1
            stateMachine.forgetLoggedTurn()
            stopSessionRecordWatcher()
            logFollower.stop()
            inspections.cancel()
            let deactivatedSubagents = subagentTracker.deactivateLiveStates()
            let clearedBackgroundTasks = clearBackgroundTasks()
            alerts.clearAllSubagentNotifications()
            let changed = deactivatedSubagents || clearedBackgroundTasks
            if changed && notify {
                onChange?(self)
            }
            return changed
        }

        guard agentKind != .shell, logFollower.transcriptPath == nil else { return false }
        // The same process may have switched conversations while tracking was off.
        // Keep live terminal signals, but rediscover the log before replaying any history.
        let hadTranscript = transcriptPath != nil || sessionID != nil
        if hadTranscript {
            probeEpoch &+= 1
            let previousID = sessionID
            let previousPath = transcriptPath
            run.detachTranscript()
            run.sessionIDBeforePause = previousID
            run.transcriptPathBeforePause = previousPath
            _ = promptController.reset(in: terminalView, surface: attachedSurface)
            _ = clearBackgroundTasks()
            logFollower.reset()
        }
        run.transcriptSearch = .forced
        scheduleForegroundInspection(.logDiscoveryEnabled)
        if hadTranscript && notify { onChange?(self) }
        return hadTranscript
    }

    @discardableResult
    public func markNotificationsRead(notify: Bool) -> Bool {
        let changed = markAttentionSeen()
        if changed && notify {
            onChange?(self)
        }
        return changed
    }

    private func markAttentionSeen() -> Bool {
        alerts.withdrawAll()
        let clearedUnread = stateMachine.markNotificationsRead()
        let acknowledgedErrors = alerts.markSubagentsSeen()
        return clearedUnread || acknowledgedErrors
    }

    public func setSubagentTreeExpanded(_ expanded: Bool, notify: Bool) {
        if subagentTracker.setExpanded(expanded), notify {
            handleSubagentsChanged()
        }
    }

    // MARK: - Prompt & Subagent Quick Jump

    @discardableResult
    public func jumpToPrompt(id promptID: String) -> Bool {
        guard !hasExited else { return false }
        return promptController.jumpToPrompt(
            id: promptID,
            in: terminalView,
            surface: attachedSurface,
            settings: settings.values
        )
    }

    @discardableResult
    public func jumpToSubagent(id subagentID: String) -> Bool {
        guard !hasExited else { return false }
        guard let node = subagentTracker.nodes.first(where: { $0.id == subagentID }) else {
            return false
        }
        return promptController.jumpToSubagent(
            node,
            in: terminalView,
            surface: attachedSurface,
            settings: settings.values
        )
    }

    @discardableResult
    public func mergePromptEntries(_ incoming: [PromptHistoryEntry]) -> Bool {
        promptController.merge(incoming)
    }

    public static func extractInputPrompt(fromScreenTail screenTail: String, agentKind: AgentKind) -> String? {
        PromptHistoryController.extractInputPrompt(fromScreenTail: screenTail, agentKind: agentKind)
    }

    // MARK: - Event-Driven Off-MainActor Foreground Process Inspection

    func scheduleForegroundInspection(_ policy: InspectionPolicy) {
        guard !hasExited else { return }
        inspections.start(delaysMs: policy.delaysMs, keepingLonger: policy.yieldsToLonger) { [weak self] isLast in
            guard let self, !self.hasExited else { return true }
            return await self.inspectForeground(isLastAttempt: isLast)
        }
    }

    /// A signal from the terminal may be the first sign of an agent, or come just after it created its log.
    func inspectForegroundAfterSignal(_ policy: InspectionPolicy) {
        if trackedAgentPID == nil {
            if !isForegroundStillInTrackedSSH {
                scheduleForegroundInspection(policy)
            }
        } else if agentKind != .shell, isMissingTranscript, !inspections.isPending, canAttemptTranscriptDiscoveryNow() {
            scheduleForegroundInspection(.agentActive)
        }
    }

    /// Returns whether there is nothing left to look for: the agent is tracked and, if they are
    /// wanted, so is its log, which a new agent takes a while to create. An agent that says which
    /// log it is on may be about to say another.
    private func inspectForeground(isLastAttempt: Bool) async -> Bool {
        guard let foregroundPID else { return false }
        let probe = makeForegroundProbe(foregroundPID: foregroundPID)
        let consumeCommandFinished = pendingCommandFinishedReset
        let result = await Task.detached(priority: .utility) { probe.run() }.value
        guard !Task.isCancelled, !hasExited else { return true }
        guard result.probeEpoch == probeEpoch else { return false }

        if consumeCommandFinished {
            pendingCommandFinishedReset = false
        }
        let previousPath = transcriptPath
        let previousSessionID = sessionID
        applyForegroundInspection(
            result,
            triggeredByCommandFinished: consumeCommandFinished,
            isFinalDiscoveryAttempt: isLastAttempt
        )
        let needsTranscript = settings.values.autoDiscoverTranscriptPrompts && isMissingTranscript
        let conversationSwitched = (transcriptPath != previousPath || sessionID != previousSessionID)
        if conversationSwitched {
            run.mayBeSwitchingConversation = false
        }
        if trackedAgentPID == nil {
            return sshConnection != nil
        }
        if needsTranscript {
            return false
        }
        if run.isTranscriptRecorded && run.mayBeSwitchingConversation && !conversationSwitched {
            return false
        }
        return true
    }

    /// Public entry point for deterministic telemetry simulation tests.
    @discardableResult
    public func applySimulatedScreenTail(_ screenTail: String) -> Bool {
        guard !hasExited, agentKind != .shell else { return false }
        guard !stateMachine.hasProgressOwnership else { return false }
        guard let inferred = AgentStatusTelemetry.classifyScreenTail(screenTail, agentKind: agentKind) else {
            return false
        }
        let signal: StatusSignal = if inferred == .idle, usesLogForCompletionAuthority {
            .idle(.cancelled)
        } else {
            StatusSignal(inferred)
        }
        return applyTelemetry(signal, from: .inferred)
    }

    private func makeForegroundProbe(foregroundPID: pid_t) -> ForegroundProbe {
        let findsTranscript = isMissingTranscript && canAttemptTranscriptDiscoveryNow()
        let occupiedPaths = claimedTranscriptPathsProvider?(id) ?? []
        return ForegroundProbe(
            foregroundPID: foregroundPID,
            watchedPID: trackedAgentPID,
            watchedSSHPID: trackedSSHPID,
            currentWorkingDirectory: workingDirectory,
            settings: settings.values,
            findsTranscript: findsTranscript,
            occupiedTranscriptPaths: occupiedPaths,
            retiredTranscriptPaths: retiredTranscriptPaths,
            sessionCreatedAt: sessionCreatedAt,
            existingAgentStartTime: run.startTime,
            existingIsResuming: run.isResuming,
            existingSessionID: sessionID,
            existingHasExactSessionID: run.hasExactSessionID,
            existingIsTranscriptRecorded: run.isTranscriptRecorded,
            probeEpoch: probeEpoch
        )
    }

    func applyForegroundInspection(
        _ result: ForegroundProbe.Result,
        triggeredByCommandFinished: Bool,
        isFinalDiscoveryAttempt: Bool = true
    ) {
        guard !hasExited else { return }
        if let resultEpoch = result.probeEpoch, resultEpoch != probeEpoch {
            return
        }

        guard let inspection = result.inspection else {
            if let watchedPID = trackedAgentPID, !result.isWatchedAgentAlive {
                handleWatchedAgentExit(pid: watchedPID)
            }
            if trackedSSHPID != nil, !result.isWatchedSSHAlive {
                if clearSSHConnection() {
                    onChange?(self)
                }
            }
            return
        }

        var changed = false
        if let directory = result.workingDirectory, let project = result.project {
            changed = location.apply(project, at: directory)
        }

        if let detectedAgent = inspection.detectedAgent {
            if clearSSHConnection() {
                changed = true
            }
            if trackAgent(detectedAgent, found: inspection, result: result, isFinalDiscoveryAttempt: isFinalDiscoveryAttempt) {
                changed = true
            }
        } else {
            pendingEarlyProgress = nil
            if let watchedPID = trackedAgentPID, !result.isWatchedAgentAlive {
                handleWatchedAgentExit(pid: watchedPID)
                return
            }
            // Only when an agent has been here, so as not to wipe the title and notifications of a
            // shell, and not while one may still be starting unless its command has finished.
            let showsAgent = agentKind != .shell
            let hasLeftAgent = triggeredByCommandFinished
                ? showsAgent || trackedAgentPID != nil
                : showsAgent && trackedAgentPID == nil
            if launchAgentKind == .shell, hasLeftAgent,
               resetActiveAgentRun(fallbackAgentKind: .shell, clearOSCTitle: true)
            {
                changed = true
            }

            if agentKind == .shell,
               let ssh = inspection.sshConnection,
               let sshPID = inspection.sshPID
            {
                let fgPGID = result.probedForegroundPID ?? foregroundPID ?? sshPID
                if trackSSHConnection(ssh, pid: sshPID, foregroundPGID: fgPGID) {
                    changed = true
                }
            } else if clearSSHConnection() {
                changed = true
            }
        }

        if changed {
            onChange?(self)
        }
    }

    // MARK: - Tracking an Agent

    /// Brings the tab up to date with an agent found in the foreground. Returns whether anything
    /// that the tab shows has changed.
    private func trackAgent(
        _ detectedAgent: AgentKind,
        found inspection: ForegroundInspection,
        result: ForegroundProbe.Result,
        isFinalDiscoveryAttempt: Bool
    ) -> Bool {
        let hasReplacedAgent = trackedAgentPID != nil
            && inspection.agentPID != nil
            && trackedAgentPID != inspection.agentPID

        let isNewAgent = trackedAgentPID == nil || hasReplacedAgent
        var changed = beginRunIfNeeded(for: inspection, hasReplacedAgent: hasReplacedAgent)
        run.wasLaunchedToResume = inspection.isResumingSession
        changed = run.adoptSessionID(
            inspection.resumedSessionID,
            hasExplicitTarget: inspection.hasExplicitSessionTarget
        ) || changed
        changed = stateMachine.setAgentKind(detectedAgent) || changed
        changed = applySignalsFromBeforeDetection(of: detectedAgent) || changed

        if let pid = inspection.agentPID {
            run.pid = pid
            exitWatcher.watch(pid: pid) { [weak self] exitedPID in
                self?.handleWatchedAgentExit(pid: exitedPID)
            }
        }

        changed = followTranscript(in: result, of: detectedAgent, isFinalAttempt: isFinalDiscoveryAttempt) || changed
        syncSessionRecordWatcher(path: result.sessionRecordWatchPath)
        if hasReplacedAgent, settings.values.autoDiscoverTranscriptPrompts, isMissingTranscript {
            scheduleForegroundInspection(.agentStarting)
        }
        if isNewAgent, status != .waitingInput, !(agentKind == .agy && hasAuthoritativeAttachedLog) {
            screenMonitor.start(afterMs: 0, mode: .periodic)
        }
        return changed
    }

    /// Starts a run for an agent that has just appeared, clearing what the shell or another agent left.
    private func beginRunIfNeeded(for inspection: ForegroundInspection, hasReplacedAgent: Bool) -> Bool {
        if hasReplacedAgent {
            endCurrentRun()
            stateMachine.replaceAgent()
            run.startTime = inspection.agentStartTime ?? Date()
            run.transcriptSearch.force()
            _ = promptController.reset(in: terminalView, surface: attachedSurface)
            logFollower.reset()
            return true
        }
        if agentKind == .shell {
            stateMachine.resetRunTelemetry()
            run.startTime = inspection.agentStartTime ?? Date()
            return promptController.reset(in: terminalView, surface: attachedSurface)
        }
        if run.startTime == nil {
            run.startTime = inspection.agentStartTime ?? sessionCreatedAt
        }
        return false
    }

    /// An agent may report progress and set the title before its process has been identified.
    private func applySignalsFromBeforeDetection(of detectedAgent: AgentKind) -> Bool {
        var changed = false
        if let early = pendingEarlyProgress {
            pendingEarlyProgress = nil
            if early.at.duration(to: ContinuousClock.now) <= Self.earlyProgressPromotionWindow {
                let outcome = stateMachine.applyProgressReport(state: early.state, context: attention)
                handleTransitionOutcome(outcome, notifyChange: false)
                changed = outcome.changed
            }
        }
        let outcome = stateMachine.promoteInitialOSCTitleIfNeeded(for: detectedAgent, context: attention)
        handleTransitionOutcome(outcome, notifyChange: false)
        return outcome.changed || changed
    }

    /// Follows the log the agent is on, if it is known by now and prompts are to be read from it.
    private func followTranscript(
        in result: ForegroundProbe.Result,
        of detectedAgent: AgentKind,
        isFinalAttempt: Bool
    ) -> Bool {
        var changed = false
        switch result.currentTranscript {
        case .unknown:
            break
        case let .notWrittenYet(newSessionID):
            changed = followRecordedPendingConversation(sessionID: newSessionID) || changed
        case let .at(path, newSessionID):
            changed = followRecordedTranscript(at: path, sessionID: newSessionID, agentKind: detectedAgent) || changed
        }

        if let knownPath = transcriptPath {
            if logFollower.transcriptPath != knownPath || logFollower.agentKind != detectedAgent {
                startTranscriptWatcherIfNeeded(path: knownPath, agentKind: detectedAgent)
            }
            return changed
        }

        guard isMissingTranscript, settings.values.autoDiscoverTranscriptPrompts else { return changed }
        // Authoritative process record confirmed the file is not written yet — do not attach a guess.
        if case .notWrittenYet = result.currentTranscript {
            return changed
        }
        if let rawPath = result.discoveredTranscriptPath {
            let path = PathUtils.canonicalPath(rawPath)
            let isExact = result.discoveredTranscriptIsExact
            if isAvailableTranscript(path, isExactOrAuthoritative: isExact) {
                // If waiting on an exact ID, reject heuristic discoveries that do not match it.
                if run.hasExactSessionID && !isExact {
                    return changed
                }
                let changedConversationAfterPause: Bool = if let previous = run.sessionIDBeforePause {
                    if let next = AgentLogAdapterRegistry.adapter(for: detectedAgent)?.sessionID(forMainTranscriptPath: path) {
                        previous != next && !next.hasPrefix(previous)
                    } else if let prevPath = run.transcriptPathBeforePause {
                        PathUtils.canonicalPath(prevPath) != path
                    } else {
                        false
                    }
                } else if let prevPath = run.transcriptPathBeforePause {
                    PathUtils.canonicalPath(prevPath) != path
                } else {
                    false
                }
                if changedConversationAfterPause {
                    switchConversation(toSessionID: nil, isRecorded: false)
                }
                retiredTranscriptPaths.remove(path)
                run.attachTranscript(path: path, agentKind: detectedAgent, isExact: isExact)
                startTranscriptWatcherIfNeeded(path: path, agentKind: detectedAgent)
                return true
            }
        }
        if isFinalAttempt, result.didAttemptTranscriptDiscovery || result.discoveredTranscriptPath != nil {
            run.transcriptSearch.recordMiss()
        }
        return changed
    }

    /// Re-checks live occupancy on `@MainActor` using the exact same rule as `TranscriptFilter`:
    /// never claim a path currently occupied by another tab; forbid retired paths only for
    /// heuristic guesses while allowing exact IDs and authoritative process records to recover them.
    private func isAvailableTranscript(_ path: String, isExactOrAuthoritative: Bool) -> Bool {
        guard !path.isEmpty else { return false }
        if claimedTranscriptPathsProvider?(id).contains(path) == true {
            return false
        }
        if !isExactOrAuthoritative && retiredTranscriptPaths.contains(path) {
            return false
        }
        return true
    }

    // MARK: - Ending an Agent Run

    /// Forgets everything known about the current agent process and withdraws its alerts.
    /// Callers decide what happens to the status, prompts, and subagents it leaves behind.
    private func endCurrentRun() {
        probeEpoch &+= 1
        cancelPendingTitleAttention()
        retireCurrentTranscriptPath()
        stopSessionRecordWatcher()
        screenMonitor.stop()
        alerts.withdrawAll()
        alerts.reset()
        _ = clearBackgroundTasks()
        run = AgentRun()
    }

    /// Handles authoritative process evidence that the same PID is on `newSessionID`, whose
    /// transcript file has not been written yet. Switching from A -> B clears A immediately and
    /// retains B's ID; re-confirming the same session changes nothing.
    private func followRecordedPendingConversation(sessionID newSessionID: String) -> Bool {
        guard settings.values.autoDiscoverTranscriptPrompts, !newSessionID.isEmpty else { return false }
        let previousID = run.sessionIDBeforePause ?? sessionID
        let isDifferentConversation = previousID != newSessionID && (previousID != nil || transcriptPath != nil)
        if isDifferentConversation {
            switchConversation(toSessionID: newSessionID, isRecorded: true)
            scheduleForegroundInspection(.logExpected)
            return true
        }
        if !run.isTranscriptRecorded || run.sessionID != newSessionID {
            run.switchConversation(toSessionID: newSessionID, isRecorded: true)
            return true
        }
        return false
    }

    /// Follows the log that the agent authoritatively says it is on. Returns whether the attached
    /// conversation changed.
    private func followRecordedTranscript(at rawPath: String, sessionID newSessionID: String, agentKind: AgentKind) -> Bool {
        let path = PathUtils.canonicalPath(rawPath)
        guard settings.values.autoDiscoverTranscriptPrompts, !path.isEmpty else { return false }

        let isOccupiedByOtherTab = claimedTranscriptPathsProvider?(id).contains(path) == true
        let previousID = run.sessionIDBeforePause ?? sessionID
        let previousPath = (run.transcriptPathBeforePause ?? transcriptPath).map { PathUtils.canonicalPath($0) }
        let isDifferentConversation = (previousPath != nil && previousPath != path)
            || (previousID != nil && previousID != newSessionID)

        if isOccupiedByOtherTab {
            // The process genuinely moved to a different conversation that another tab currently
            // holds: leave A cleanly and wait under B's ID without stealing the occupied file.
            if isDifferentConversation {
                switchConversation(toSessionID: newSessionID, isRecorded: true)
                scheduleForegroundInspection(.logExpected)
                return true
            }
            return false
        }

        if path == transcriptPath && run.isTranscriptRecorded && sessionID == newSessionID {
            return false
        }

        if isDifferentConversation {
            switchConversation(toSessionID: newSessionID, isRecorded: true)
        }
        retiredTranscriptPaths.remove(path)
        run.attachTranscript(path: path, agentKind: agentKind, sessionID: newSessionID, isRecorded: true, isExact: true)
        startTranscriptWatcherIfNeeded(path: path, agentKind: agentKind)
        return true
    }

    /// Unified conversation-lifecycle reset for same-PID switches (A -> B) or interactive `/resume`.
    /// Stops A's tracking/search/callbacks, clears A's derived title, signal authority, completion
    /// state, prompts, subagents, unread status, alerts and dedup ledger while preserving the
    /// terminal, custom tab title, group, PID exit-watcher, and any subsequent signals from B.
    private func switchConversation(toSessionID newSessionID: String?, isRecorded: Bool) {
        probeEpoch &+= 1
        cancelPendingTitleAttention()
        retireCurrentTranscriptPath()
        cancelPendingInspections()
        _ = promptController.reset(in: terminalView, surface: attachedSurface)
        _ = clearBackgroundTasks()
        logFollower.reset()
        alerts.withdrawAll()
        alerts.reset()
        stateMachine.switchConversation()
        if let newSessionID, !newSessionID.isEmpty {
            run.switchConversation(toSessionID: newSessionID, isRecorded: isRecorded)
        } else {
            run.detachTranscript()
        }
    }

    /// Lets go of the current log and forgets what it said, because the agent moves to another one.
    private func leaveTranscript() {
        switchConversation(toSessionID: nil, isRecorded: false)
    }

    private func retireCurrentTranscriptPath() {
        guard let prevPath = transcriptPath, !prevPath.isEmpty else { return }
        let canonical = PathUtils.canonicalPath(prevPath)
        guard !canonical.isEmpty else { return }
        retiredTranscriptPaths.insert(canonical)
    }

    @discardableResult
    private func resetActiveAgentRun(fallbackAgentKind: AgentKind, clearOSCTitle: Bool) -> Bool {
        endCurrentRun()
        cancelPendingInspections()
        exitWatcher.stop()
        pendingEarlyProgress = nil
        promptController.clearPendingSubmittedPrompt()

        var changed = stateMachine.resetRun(
            fallbackAgentKind: fallbackAgentKind,
            clearOSCTitle: clearOSCTitle
        )
        if fallbackAgentKind == .shell {
            changed = promptController.reset(in: terminalView, surface: attachedSurface) || changed
            if !subagentTracker.nodes.isEmpty {
                changed = true
            }
            logFollower.reset()
        } else {
            logFollower.stop()
            if subagentTracker.finishAll() {
                changed = true
            }
        }
        if clearBackgroundTasks() {
            changed = true
        }
        return changed
    }

    private func handleWatchedAgentExit(pid: pid_t) {
        guard !hasExited, trackedAgentPID == pid else { return }

        let changed = resetActiveAgentRun(
            fallbackAgentKind: launchAgentKind,
            clearOSCTitle: launchAgentKind == .shell
        )
        if changed {
            onChange?(self)
        }

        // Refresh shell CWD once after the foreground agent exits.
        scheduleForegroundInspection(.agentExited)
    }

    // MARK: - Tracking an SSH Session

    @discardableResult
    private func trackSSHConnection(
        _ connection: SSHConnectionInfo,
        pid: pid_t,
        foregroundPGID: pid_t
    ) -> Bool {
        let changed = (sshConnection != connection)
        sshConnection = connection
        trackedSSHPID = pid
        trackedSSHForegroundPGID = foregroundPGID
        sshExitWatcher.watch(pid: pid) { [weak self] exitedPID in
            self?.handleWatchedSSHExit(pid: exitedPID)
        }
        return changed
    }

    @discardableResult
    private func clearSSHConnection() -> Bool {
        sshExitWatcher.stop()
        trackedSSHPID = nil
        trackedSSHForegroundPGID = nil
        guard sshConnection != nil else { return false }
        sshConnection = nil
        return true
    }

    private func handleWatchedSSHExit(pid: pid_t) {
        guard !hasExited, trackedSSHPID == pid else { return }
        if clearSSHConnection() {
            onChange?(self)
        }
        // Refresh local shell CWD once after SSH exits.
        scheduleForegroundInspection(.agentExited)
    }

    // MARK: - Keyboard Submission & Post-Key Feedback

    private func handleWillSubmitReturnKey() {
        guard !hasExited, let surface = attachedSurface else { return }

        if agentKind == .shell {
            promptController.clearPendingSubmittedPrompt()
            return
        }

        let screenTail = surface.readScreenText(fromRow: lastScrollbar?.viewportStartRow ?? 0)
        _ = promptController.recordPendingSubmission(
            fromScreenTail: screenTail,
            agentKind: agentKind,
            anchorRow: lastScrollbar?.promptAnchorRow
        )
    }

    private func handleSubmitReturnKey() {
        let submitted = promptController.consumePendingSubmittedPrompt()

        if agentKind == .shell {
            stateMachine.recordTitleBeforeCommand()
        } else {
            cancelPendingTitleAttention()
            var changed = markAttentionSeen()
            let wasStoppedOnError = hasFailedRequest && status == .waitingInput
            if hasAuthoritativeAttachedLog {
                // With a live `kqueue`-tailed transcript, Return on an idle (or already running)
                // tab may be a local TUI action (viewing a background command, `/tasks`, `/help`).
                // Never clear `loggedTurn` or guess `.running` from screen text; real prompts
                // immediately write `USER_INPUT` / `user` to the log and drive `.running` cleanly.
                if wasStoppedOnError {
                    stateMachine.noteUserSubmission()
                    if applyTelemetry(.idle(.cancelled), from: .inferred, notifyChange: false) {
                        changed = true
                    }
                } else if status == .waitingInput {
                    stateMachine.noteUserSubmission()
                    if !stateMachine.hasProgressOwnership {
                        screenMonitor.start(afterMs: 180, isQuickProbe: true)
                    }
                }
            } else {
                stateMachine.noteUserSubmission()
                if wasStoppedOnError, applyTelemetry(.idle(.cancelled), from: .inferred, notifyChange: false) {
                    changed = true
                }

                if !stateMachine.hasProgressOwnership {
                    if status == .waitingInput {
                        screenMonitor.start(afterMs: 180, isQuickProbe: true)
                    } else if let submitted, !submitted.isEmpty, !AgentStatusTelemetry.isExitCommand(submitted) {
                        if applyTelemetry(.running, from: .inferred, notifyChange: false) {
                            changed = true
                        }
                        screenMonitor.start(afterMs: 900, isQuickProbe: false)
                    } else {
                        screenMonitor.start(afterMs: 200, isQuickProbe: true)
                    }
                }
            }

            let isExitInput = submitted.map(AgentStatusTelemetry.isExitCommand) ?? false
            if !isExitInput {
                if let submitted, Self.isInteractiveResumeCommand(submitted), !run.isTranscriptRecorded {
                    run.awaitResumedTranscript()
                    // Nothing will tell when the agent has moved, so make room for the next log now.
                    if !isMissingTranscript {
                        leaveTranscript()
                        changed = true
                    }
                }
                run.transcriptSearch.liftSuppression()
                if settings.values.autoDiscoverTranscriptPrompts && isMissingTranscript {
                    run.transcriptSearch.force()
                }
            }

            if changed {
                onChange?(self)
            }
        }

        let isExitingAgent = agentKind != .shell && (submitted.map(AgentStatusTelemetry.isExitCommand) ?? false)
        let isSlashCommand = agentKind != .shell
            && submitted?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") == true
        if isSlashCommand && !isExitingAgent {
            run.mayBeSwitchingConversation = true
        }

        if isExitingAgent {
            run.transcriptSearch.suppress(until: Date().addingTimeInterval(Self.exitDiscoverySuppressionSeconds))
            scheduleForegroundInspection(.exitRequested)
        } else if trackedAgentPID == nil {
            if !isForegroundStillInTrackedSSH {
                pendingEarlyProgress = nil
                scheduleForegroundInspection(.agentStarting)
            }
        } else if run.transcriptSearch.isForced {
            scheduleForegroundInspection(.logExpected)
        } else if isMissingTranscript {
            scheduleForegroundInspection(.agentActive)
        } else if watchedSessionRecordPath != nil {
            // Process session record (`sessions/<pid>.json`) is watched via `kqueue`, so ordinary
            // prompts need zero `libproc` probing; only probe on explicit slash commands.
            if isSlashCommand {
                scheduleForegroundInspection(.recordedLogMayChange)
            }
        } else if run.isTranscriptRecorded {
            if isSlashCommand || run.mayBeSwitchingConversation {
                scheduleForegroundInspection(.recordedLogMayChange)
            } else if submitted == nil {
                scheduleForegroundInspection(.agentActive)
            }
        } else if isSlashCommand || run.mayBeSwitchingConversation || submitted == nil {
            scheduleForegroundInspection(.agentActive)
        }
    }

    private func handlePostKeyDown(_ event: NSEvent) {
        guard !hasExited, agentKind != .shell else { return }
        cancelPendingTitleAttention()

        if hasUnreadNotification {
            markNotificationsRead()
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isEsc = (event.keyCode == KeyCode.escape)
        let isCtrlC = modifiers.contains(.control)
            && event.charactersIgnoringModifiers?.lowercased() == "c"
        let isInterruption = isEsc || isCtrlC
        if isInterruption {
            stateMachine.noteUserInterruption()
        }
        if !stateMachine.hasProgressOwnership {
            if status == .waitingInput {
                screenMonitor.start(afterMs: 180, isQuickProbe: true)
            } else if status == .running && isInterruption {
                screenMonitor.start(afterMs: 250, isQuickProbe: true)
            }
        }
    }

    // MARK: - Reading the Screen

    func inferStatusFromScreen() -> AgentStatus? {
        let text = screenTextProvider?() ?? attachedSurface?.readScreenText(fromRow: lastScrollbar?.viewportStartRow ?? 0)
        return text.flatMap { AgentStatusTelemetry.classifyScreenTail($0, agentKind: agentKind) }
    }

    private func cancelPendingInspections() {
        inspections.cancel()
        screenMonitor.stop()
    }

    // MARK: - Background Tasks & Debounced Title Attention

    private func resolveBackgroundAwareLogSignal(_ signal: StatusSignal) -> StatusSignal {
        guard hasActiveBackgroundWork else { return signal }
        switch signal {
        case .idle(.completed):
            return .idle(.waitingInBackground)
        case .idle(.replayed(completed: true)):
            return .idle(.replayed(completed: false))
        default:
            return signal
        }
    }

    @discardableResult
    private func applyBackgroundTaskEvents(_ events: [BackgroundTaskEvent]) -> Bool {
        let previous = activeBackgroundTasks
        for event in events {
            switch event {
            case let .updated(update):
                if update.isFinished {
                    activeBackgroundTasks.removeAll { $0.id == update.id }
                } else if let idx = activeBackgroundTasks.firstIndex(where: { $0.id == update.id }) {
                    if let summary = update.summary, !summary.isEmpty {
                        activeBackgroundTasks[idx].summary = summary
                    }
                } else {
                    activeBackgroundTasks.append(BackgroundTaskInfo(
                        id: update.id,
                        summary: update.summary,
                        startedAt: update.timestamp
                    ))
                }

            case let .syncActive(liveTasks, _):
                let existingByID = Dictionary(uniqueKeysWithValues: activeBackgroundTasks.map { ($0.id, $0) })
                activeBackgroundTasks = liveTasks.map { update in
                    if var existing = existingByID[update.id] {
                        if let summary = update.summary, !summary.isEmpty {
                            existing.summary = summary
                        }
                        return existing
                    }
                    return BackgroundTaskInfo(
                        id: update.id,
                        summary: update.summary,
                        startedAt: update.timestamp
                    )
                }
            }
        }
        return activeBackgroundTasks != previous
    }

    @discardableResult
    private func clearBackgroundTasks() -> Bool {
        guard !activeBackgroundTasks.isEmpty else { return false }
        activeBackgroundTasks.removeAll()
        return true
    }

    func scheduleDeferredTitleAttention() {
        pendingTitleAttentionTask?.cancel()
        let delay = titleAttentionDebounceDuration
        pendingTitleAttentionTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, !self.hasExited else { return }
            self.pendingTitleAttentionTask = nil
            let outcome = self.stateMachine.applyDeferredTitleAttention(context: self.attention)
            self.handleTransitionOutcome(outcome, notifyChange: true)
        }
    }

    func cancelPendingTitleAttention() {
        pendingTitleAttentionTask?.cancel()
        pendingTitleAttentionTask = nil
    }

    // MARK: - Internal Helpers

    private func performLogBatch(origin: LogEventOrigin, apply: () -> Void) {
        guard !hasExited else { return }
        activeLogBatch = PendingLogBatch(origin: origin)
        apply()
        guard let batch = activeLogBatch else { return }
        activeLogBatch = nil

        // Commit side effects strictly from final batch state: main-tab slot and subagent slots
        // are reconciled independently, followed by a single coalesced `onChange`.
        if batch.clearMainBanner && batch.statusOutcome?.shouldClearDeliveredNotification != true {
            alerts.withdrawMain()
        }
        if let outcome = batch.statusOutcome {
            handleTransitionOutcome(outcome, notifyChange: false)
        }
        if batch.origin == .liveLog && status == .running {
            if let mode = screenMonitorModeWhileRunning {
                screenMonitor.start(afterMs: 900, mode: mode)
            } else {
                screenMonitor.stop()
            }
        }
        if batch.subagentsChanged {
            alerts.reviewSubagents(origin: batch.origin)
        }
        if batch.changed {
            onChange?(self)
        }
    }

    private func recordBatchOrEmitChange() {
        if activeLogBatch != nil {
            activeLogBatch?.changed = true
        } else {
            onChange?(self)
        }
    }

    @discardableResult
    func applyTelemetry(
        _ signal: StatusSignal,
        from source: TelemetrySource,
        notification: String? = nil,
        notifyChange: Bool = true
    ) -> Bool {
        let outcome = stateMachine.applyTelemetry(
            signal,
            from: source,
            notification: notification,
            context: attention
        )
        handleTransitionOutcome(outcome, notifyChange: notifyChange)
        return outcome.changed
    }

    func handleTransitionOutcome(
        _ outcome: AgentStatusTransitionOutcome,
        notifyChange: Bool
    ) {
        if outcome.shouldStopScreenTurnMonitor {
            screenMonitor.stop()
        }
        if outcome.changed, status == .running,
           isMissingTranscript, settings.values.autoDiscoverTranscriptPrompts
        {
            scheduleForegroundInspection(.turnWithoutLog)
        }
        alerts.apply(outcome)
        if outcome.changed && notifyChange {
            onChange?(self)
        }
    }

    private func handleSubagentsChanged() {
        guard !hasExited else { return }
        if activeLogBatch != nil {
            activeLogBatch?.changed = true
            activeLogBatch?.subagentsChanged = true
            return
        }
        alerts.reviewSubagents(origin: .liveLog)
        onChange?(self)
    }

    private func canAttemptTranscriptDiscoveryNow() -> Bool {
        settings.values.autoDiscoverTranscriptPrompts && run.transcriptSearch.canAttempt()
    }

    private func syncSessionRecordWatcher(path: String?) {
        guard settings.values.autoDiscoverTranscriptPrompts,
              let path, !path.isEmpty
        else {
            stopSessionRecordWatcher()
            return
        }
        let normalized = PathUtils.normalize(path)
        guard !normalized.isEmpty else {
            stopSessionRecordWatcher()
            return
        }
        guard watchedSessionRecordPath != normalized else { return }
        watchedSessionRecordPath = normalized
        if sessionRecordWatcher == nil {
            sessionRecordWatcher = SessionRecordWatcher { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.hasExited, self.settings.values.autoDiscoverTranscriptPrompts else {
                            return
                        }
                        self.scheduleForegroundInspection(.logDiscoveryEnabled)
                    }
                }
            }
        }
        sessionRecordWatcher?.watch(path: normalized)
    }

    private func stopSessionRecordWatcher() {
        watchedSessionRecordPath = nil
        sessionRecordWatcher?.stopAsync()
        sessionRecordWatcher = nil
    }

    private func startTranscriptWatcherIfNeeded(
        path: String,
        agentKind: AgentKind
    ) {
        guard !hasExited, !path.isEmpty else { return }
        guard settings.values.autoDiscoverTranscriptPrompts else { return }
        logFollower.follow(transcriptPath: path, agentKind: agentKind, agentStartedAt: run.startTime)
    }

    private static func isInteractiveResumeCommand(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "/resume"
            || lower.hasPrefix("/resume ")
            || lower == "/continue"
            || lower.hasPrefix("/continue ")
    }
}

extension TerminalSession: ScreenTurnMonitorHost {
    var isScreenWorthReading: Bool {
        !hasExited && agentKind != .shell && !stateMachine.hasProgressOwnership
    }

    var canInferTurnEnd: Bool { stateMachine.canInferTurnEnd }
    var hasFailedRequest: Bool { [.failed, .stoppedOnError].contains(stateMachine.loggedTurn) }

    func applyScreenSignal(_ signal: StatusSignal) {
        applyTelemetry(signal, from: .inferred)
    }

    func endTurn(ifConfirmedBy confirmation: inout ScreenIdleConfirmation) {
        guard stateMachine.authority == .none,
              stateMachine.loggedTurn != .open,
              confirmation.confirm(
                  isTurnOpenInLog: false,
                  lastLogStatusAt: run.lastLogStatusAt
              )
        else { return }
        guard !hasFailedRequest else {
            // Remembered until the next prompt, so that any key press counts as having seen it.
            applyTelemetry(.waitingInput, from: .inferred, notification: AgentSessionStateMachine.stoppedOnErrorNote)
            return
        }
        if usesLogForCompletionAuthority {
            applyScreenSignal(.idle(.cancelled))
        } else {
            applyScreenSignal(.idle(hasActiveBackgroundWork ? .waitingInBackground : .completed))
        }
    }
}

// MARK: - Life of the Surface and Its Commands

extension TerminalSession: TerminalSurfaceLifecycleDelegate {
    public func terminalDidAttachSurface(_ surface: TerminalSurface) {
        attachedSurface = surface
        scheduleForegroundInspection(.terminalOpened)
    }

    public func terminalDidDetachSurface() {
        attachedSurface = nil
        cancelPendingTitleAttention()
        cancelPendingInspections()
        promptController.cancelTasks()
        exitWatcher.stop()
        sshExitWatcher.stop()
        trackedSSHPID = nil
        trackedSSHForegroundPGID = nil
        stopSessionRecordWatcher()
        logFollower.stop()
        stateMachine.forgetLoggedTurn()
    }
}

extension TerminalSession: TerminalSurfaceCommandFinishedDelegate {
    public func terminalDidFinishCommand(exitCode _: Int?, durationNanos _: UInt64) {
        guard !isForegroundStillInTrackedSSH else { return }
        pendingEarlyProgress = nil
        pendingCommandFinishedReset = true
        scheduleForegroundInspection(.commandFinished)
    }
}

extension TerminalSession: TerminalSurfaceProgressReportDelegate {
    public func terminalDidReportProgress(state: TerminalProgressState, percent _: Int?) {
        guard !hasExited else { return }
        cancelPendingTitleAttention()
        inspectForegroundAfterSignal(.progressReported)
        guard agentKind != .shell else {
            pendingEarlyProgress = (state, ContinuousClock.now)
            return
        }

        let outcome = stateMachine.applyProgressReport(
            state: state,
            context: attention,
            suppressCompletion: hasActiveBackgroundWork
        )
        handleTransitionOutcome(outcome, notifyChange: true)
    }
}

extension TerminalSession: TerminalSurfaceCloseDelegate {
    public func terminalDidClose(processAlive _: Bool) {
        guard !hasExited else { return }
        let exitedHandler = onExited
        cleanupResources()
        exitedHandler?(self)
    }
}

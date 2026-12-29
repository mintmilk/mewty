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
    public var status: AgentStatus { stateMachine.status }
    public var oscTitle: String? { stateMachine.oscTitle }
    public var agentTitle: String? { stateMachine.agentTitle }
    public var latestNotification: String? { stateMachine.latestNotification }
    public var hasUnreadNotification: Bool { stateMachine.hasUnreadNotification }
    public var hasCompletedTurn: Bool { stateMachine.hasCompletedTurn || !promptController.entries.isEmpty }
    public var promptHistory: [PromptHistoryEntry] { promptController.entries }
    public var subagents: [SubagentNode] { subagentTracker.nodes }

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
    let promptController = PromptHistoryController()
    let location: TabLocation
    let alerts: TabAlerts
    var stateMachine: AgentSessionStateMachine
    private var run = AgentRun()

    private(set) weak var attachedSurface: TerminalSurface?
    var lastScrollbar: TerminalScrollbar?
    private var titleOverride: String?
    private var pendingCommandFinishedReset = false
    /// Logs this tab has moved on from.
    private var retiredTranscriptPaths = RecentSet<String>(capacity: 32)
    private var pendingEarlyProgress: (state: TerminalProgressState, at: ContinuousClock.Instant)?

    let inspections = RetrySchedule()
    let screenMonitor = ScreenTurnMonitor()

    var attention: AttentionContext {
        AttentionContext(
            isTabSelected: isTabSelected,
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
        if agentKind == .shell,
           settings.values.allowProgramsToSetTitle,
           let oscTitle, !oscTitle.isEmpty
        {
            return oscTitle
        }
        if agentKind != .shell {
            return "\(projectName) · \(agentKind.displayName)"
        }
        return projectName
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
        logFollower.onPrompts = { [weak self] entries in
            guard let self, !self.hasExited else { return }
            if self.mergePromptEntries(entries) {
                self.onChange?(self)
            }
        }
        logFollower.onStatus = { [weak self] inferredStatus in
            guard let self, !self.hasExited, self.agentKind != .shell else { return }
            self.run.lastLogStatusAt = .now
            self.applyTelemetry(
                inferredStatus,
                from: .log,
                markUnreadWhenUnfocused: self.stateMachine.deservesAttention(inferredStatus)
            )
            // Approval prompts never reach the log, so watch the screen for the rest of the turn.
            if self.status == .running {
                self.screenMonitor.start(afterMs: 900, isQuickProbe: false)
            }
        }
        logFollower.onTitle = { [weak self] title, origin in
            guard let self, !self.hasExited, self.agentKind != .shell else { return }
            if self.stateMachine.applyLogTitle(title, isInitialReplay: origin == .initialReplay) {
                self.onChange?(self)
            }
        }

        let initialSettings = settings.values
        view.configuration = TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: launchCwd,
            envVars: TerminalLaunchConfiguration.surfaceEnvironment(
                settings: initialSettings,
                respectingUserGhosttyConfig: !runtime.loadedConfigFiles.isEmpty
            ),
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
        alerts.reset()
        presenter?.sessionDidTerminate(self)
        cancelPendingInspections()
        location.cancelRefresh()
        promptController.cancelTasks()
        exitWatcher.stop()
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
        guard !hasExited else { return }
        if !settings.values.autoDiscoverTranscriptPrompts {
            stateMachine.forgetLoggedTurn()
            logFollower.stop()
            return
        }

        guard agentKind != .shell || transcriptPath != nil else { return }
        if let knownPath = transcriptPath {
            startTranscriptWatcherIfNeeded(path: knownPath, agentKind: agentKind)
        } else if isMissingTranscript {
            run.transcriptSearch = .forced
            scheduleForegroundInspection(.logDiscoveryEnabled)
        }
    }

    public func markNotificationsRead() {
        markNotificationsRead(notify: true)
    }

    public func markNotificationsRead(notify: Bool) {
        let changed = markAttentionSeen()
        if changed && notify {
            onChange?(self)
        }
    }

    private func markAttentionSeen() -> Bool {
        alerts.withdraw()
        let clearedUnread = stateMachine.markNotificationsRead()
        let acknowledgedErrors = alerts.markSubagentsSeen()
        return clearedUnread || acknowledgedErrors
    }

    public func setSubagentTreeExpanded(_ expanded: Bool, notify: Bool) {
        if subagentTracker.setExpanded(expanded), notify {
            handleSubagentsChanged()
        }
    }

    public func currentProcessTree() -> [ProcessDescriptor] {
        guard !hasExited else { return [] }
        return ProcessInspector.collectProcessTree(
            foregroundPID: foregroundPID,
            trackedAgentPID: trackedAgentPID
        )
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
            scheduleForegroundInspection(policy)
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

        if consumeCommandFinished {
            pendingCommandFinishedReset = false
        }
        applyForegroundInspection(
            result,
            triggeredByCommandFinished: consumeCommandFinished,
            isFinalDiscoveryAttempt: isLastAttempt
        )
        let needsTranscript = settings.values.autoDiscoverTranscriptPrompts && isMissingTranscript
        return trackedAgentPID != nil && !needsTranscript && !run.isTranscriptRecorded
    }

    /// Public entry point for deterministic telemetry simulation tests.
    @discardableResult
    public func applySimulatedScreenTail(_ screenTail: String) -> Bool {
        guard !hasExited, agentKind != .shell else { return false }
        guard !stateMachine.hasProgressOwnership else { return false }
        guard let inferred = AgentStatusTelemetry.classifyScreenTail(screenTail, agentKind: agentKind) else {
            return false
        }
        return applyTelemetry(inferred, from: .inferred, markUnreadWhenUnfocused: inferred == .waitingInput)
    }

    private func makeForegroundProbe(foregroundPID: pid_t) -> ForegroundProbe {
        let findsTranscript = isMissingTranscript && canAttemptTranscriptDiscoveryNow()
        let excludedPaths = findsTranscript
            ? retiredTranscriptPaths.elements.union(claimedTranscriptPathsProvider?(id) ?? [])
            : []
        return ForegroundProbe(
            foregroundPID: foregroundPID,
            watchedPID: trackedAgentPID,
            currentWorkingDirectory: workingDirectory,
            settings: settings.values,
            findsTranscript: findsTranscript,
            excludedTranscriptPaths: excludedPaths,
            sessionCreatedAt: sessionCreatedAt,
            existingAgentStartTime: run.startTime,
            existingIsResuming: run.isResuming,
            existingSessionID: sessionID
        )
    }

    func applyForegroundInspection(
        _ result: ForegroundProbe.Result,
        triggeredByCommandFinished: Bool,
        isFinalDiscoveryAttempt: Bool = true
    ) {
        guard !hasExited else { return }

        guard let inspection = result.inspection else {
            if let watchedPID = trackedAgentPID, !result.isWatchedAgentAlive {
                handleWatchedAgentExit(pid: watchedPID)
            }
            return
        }

        var changed = false
        if let directory = result.workingDirectory, let project = result.project {
            changed = location.apply(project, at: directory)
        }

        if let detectedAgent = inspection.detectedAgent {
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

        var changed = beginRunIfNeeded(for: inspection, hasReplacedAgent: hasReplacedAgent)
        run.wasLaunchedToResume = inspection.isResumingSession
        changed = run.adoptSessionID(inspection.resumedSessionID) || changed
        changed = stateMachine.setAgentKind(detectedAgent) || changed
        changed = applySignalsFromBeforeDetection(of: detectedAgent) || changed

        if let pid = inspection.agentPID {
            run.pid = pid
            exitWatcher.watch(pid: pid) { [weak self] exitedPID in
                self?.handleWatchedAgentExit(pid: exitedPID)
            }
        }

        changed = followTranscript(in: result, of: detectedAgent, isFinalAttempt: isFinalDiscoveryAttempt) || changed
        if hasReplacedAgent, settings.values.autoDiscoverTranscriptPrompts, isMissingTranscript {
            scheduleForegroundInspection(.agentStarting)
        }
        return readScreenStatus() || changed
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
        if case let .at(path) = result.currentTranscript {
            changed = followRecordedTranscript(at: path, agentKind: detectedAgent)
        }

        if let knownPath = transcriptPath {
            if logFollower.transcriptPath != knownPath || logFollower.agentKind != detectedAgent {
                startTranscriptWatcherIfNeeded(path: knownPath, agentKind: detectedAgent)
            }
            return changed
        }

        guard isMissingTranscript, settings.values.autoDiscoverTranscriptPrompts else { return changed }
        if let path = result.discoveredTranscriptPath.map({ PathUtils.canonicalPath($0) }), isAvailableTranscript(path) {
            run.attachTranscript(path: path, agentKind: detectedAgent)
            startTranscriptWatcherIfNeeded(path: path, agentKind: detectedAgent)
            return true
        }
        if isFinalAttempt, result.didAttemptTranscriptDiscovery || result.discoveredTranscriptPath != nil {
            run.transcriptSearch.recordMiss()
        }
        return changed
    }

    /// Whether a log is neither another tab's nor one this tab has moved on from.
    private func isAvailableTranscript(_ path: String) -> Bool {
        !path.isEmpty
            && claimedTranscriptPathsProvider?(id).contains(path) != true
            && !retiredTranscriptPaths.contains(path)
    }

    /// Reads the status off the screen when no signal of the terminal speaks for the agent.
    private func readScreenStatus() -> Bool {
        guard stateMachine.authority == .none, let inferred = inferStatusFromScreen() else { return false }
        let changed = applyTelemetry(
            inferred,
            from: .inferred,
            markUnreadWhenUnfocused: inferred == .waitingInput,
            notifyChange: false
        )
        if status == .running {
            screenMonitor.start(afterMs: 900, isQuickProbe: false)
        }
        return changed
    }

    // MARK: - Ending an Agent Run

    /// Forgets everything known about the current agent process and withdraws its alerts.
    /// Callers decide what happens to the status, prompts, and subagents it leaves behind.
    private func endCurrentRun() {
        retireCurrentTranscriptPath()
        screenMonitor.stop()
        alerts.withdraw()
        alerts.reset()
        run = AgentRun()
    }

    /// Follows the log that the agent says it is on. Returns whether that is another one than before.
    private func followRecordedTranscript(at path: String, agentKind: AgentKind) -> Bool {
        let path = PathUtils.canonicalPath(path)
        guard settings.values.autoDiscoverTranscriptPrompts, !path.isEmpty,
              path != transcriptPath || !run.isTranscriptRecorded,
              claimedTranscriptPathsProvider?(id).contains(path) != true
        else { return false }

        let isOther = path != transcriptPath
        if isOther, !isMissingTranscript {
            leaveTranscript()
        }
        run.attachTranscript(path: path, agentKind: agentKind, isRecorded: true)
        startTranscriptWatcherIfNeeded(path: path, agentKind: agentKind)
        return isOther
    }

    /// Lets go of the current log and forgets what it said, because the agent moves to another one.
    private func leaveTranscript() {
        retireCurrentTranscriptPath()
        run.detachTranscript()
        _ = promptController.reset(in: terminalView, surface: attachedSurface)
        logFollower.reset()
        stateMachine.forgetLoggedTurn()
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
            var changed = markAttentionSeen()
            stateMachine.noteUserSubmission()

            if !stateMachine.hasProgressOwnership {
                if status == .waitingInput {
                    screenMonitor.start(afterMs: 180, isQuickProbe: true)
                } else if let submitted, !submitted.isEmpty, !AgentStatusTelemetry.isExitCommand(submitted) {
                    if applyTelemetry(.running, from: .inferred, markUnreadWhenUnfocused: false, notifyChange: false) {
                        changed = true
                    }
                    screenMonitor.start(afterMs: 900, isQuickProbe: false)
                } else {
                    screenMonitor.start(afterMs: 200, isQuickProbe: true)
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
        if isExitingAgent {
            run.transcriptSearch.suppress(until: Date().addingTimeInterval(Self.exitDiscoverySuppressionSeconds))
            scheduleForegroundInspection(.exitRequested)
        } else if trackedAgentPID == nil {
            pendingEarlyProgress = nil
            scheduleForegroundInspection(.agentStarting)
        } else if run.transcriptSearch.isForced {
            scheduleForegroundInspection(.logExpected)
        } else {
            // Any key press may have moved the agent to another conversation, as in a list of them.
            scheduleForegroundInspection(run.isTranscriptRecorded ? .recordedLogMayChange : .agentActive)
        }
    }

    private func handlePostKeyDown(_ event: NSEvent) {
        guard !hasExited, agentKind != .shell else { return }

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

    // MARK: - Internal Helpers

    @discardableResult
    func applyTelemetry(
        _ nextStatus: AgentStatus,
        from source: TelemetrySource,
        notification: String? = nil,
        markUnreadWhenUnfocused: Bool,
        notifyChange: Bool = true
    ) -> Bool {
        let outcome = stateMachine.applyTelemetryStatus(
            nextStatus,
            from: source,
            notification: notification,
            markUnreadWhenUnfocused: markUnreadWhenUnfocused,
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
        alerts.reviewSubagents()
        onChange?(self)
    }

    private func canAttemptTranscriptDiscoveryNow() -> Bool {
        settings.values.autoDiscoverTranscriptPrompts && run.transcriptSearch.canAttempt()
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

    func applyScreenStatus(_ status: AgentStatus, markUnreadWhenUnfocused: Bool) {
        applyTelemetry(status, from: .inferred, markUnreadWhenUnfocused: markUnreadWhenUnfocused)
    }

    func endTurn(ifConfirmedBy confirmation: inout ScreenIdleConfirmation) {
        guard stateMachine.authority == .none, confirmation.confirm(
            isTurnOpenInLog: stateMachine.loggedTurn == .open,
            lastLogStatusAt: run.lastLogStatusAt
        ) else { return }
        stateMachine.forgetLoggedTurn()
        applyScreenStatus(.idle, markUnreadWhenUnfocused: true)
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
        cancelPendingInspections()
        promptController.cancelTasks()
        exitWatcher.stop()
        logFollower.stop()
        stateMachine.forgetLoggedTurn()
    }
}

extension TerminalSession: TerminalSurfaceCommandFinishedDelegate {
    public func terminalDidFinishCommand(exitCode _: Int?, durationNanos _: UInt64) {
        pendingEarlyProgress = nil
        pendingCommandFinishedReset = true
        scheduleForegroundInspection(.commandFinished)
    }
}

extension TerminalSession: TerminalSurfaceProgressReportDelegate {
    public func terminalDidReportProgress(state: TerminalProgressState, percent _: Int?) {
        guard !hasExited else { return }
        inspectForegroundAfterSignal(.progressReported)
        guard agentKind != .shell else {
            pendingEarlyProgress = (state, ContinuousClock.now)
            return
        }

        let outcome = stateMachine.applyProgressReport(state: state, context: attention)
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

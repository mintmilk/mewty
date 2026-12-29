import AppKit
import Darwin
import Foundation
import GhosttyTerminal

/// Coordinates one `MewtyTerminalView` (`libghostty` `.exec` surface), delegating launch config,
/// status state-fusion, prompt history / L1 subagent scrollback navigation, and host UI presentation.
@MainActor
public final class TerminalSession: TabSessionProviding {
    private static let exitDiscoverySuppressionSeconds: TimeInterval = 3.0
    private static let logSearchDuringTurnMs: [UInt64] = [1_000, 2_000, 4_000, 8_000, 15_000]
    private static let conversationCheckMs: [UInt64] = [150, 600, 2_000]
    private static let earlyProgressPromotionWindow: Duration = .seconds(2)
    private static let maxRetiredTranscriptPaths = 32

    public let id: UUID
    public let terminalView: MewtyTerminalView
    public let subagentTracker: SubagentTracker
    public let logFollower: AgentLogFollower

    public private(set) var workingDirectory: String
    public private(set) var projectName: String
    public private(set) var gitBranch: String?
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
    private let settings: MewtySettings
    private let isAppActiveProvider: @MainActor () -> Bool
    private let screenTextProvider: (@MainActor () -> String?)?
    private let sessionCreatedAt: Date
    private let exitWatcher = ProcessExitWatcher()
    private let promptController = PromptHistoryController()
    private var stateMachine: AgentSessionStateMachine
    private var run = AgentRun()

    private(set) weak var attachedSurface: TerminalSurface?
    private var lastScrollbar: TerminalScrollbar?
    private var titleOverride: String?
    private var reportedWorkingDirectory: String?
    private var pendingCommandFinishedReset = false
    private var retiredTranscriptPaths: Set<String> = []
    private var pendingEarlyProgress: (state: TerminalProgressState, at: ContinuousClock.Instant)?

    let inspections = RetrySchedule()
    private let screenMonitor = ScreenTurnMonitor()
    private var projectInfoTask: Task<Void, Never>?

    private var isApplicationActive: Bool {
        isAppActiveProvider()
    }

    private var isViewedByUser: Bool {
        isTabSelected && isApplicationActive
    }

    private var isMissingTranscript: Bool {
        run.transcriptPath == nil && logFollower.transcriptPath == nil
    }

    /// Authoritative CWD for inheriting into new sibling tabs:
    /// kernel `PROC_PIDVNODEPATHINFO` on foreground PID -> OSC 7 -> launch CWD -> home.
    public var resolvedWorkingDirectory: String {
        if let pid = foregroundPID,
           let kernelCwd = ProcessInspector.workingDirectory(pid: pid),
           TerminalLaunchConfiguration.isUsableDirectory(kernelCwd)
        {
            return kernelCwd
        }
        if let reportedWorkingDirectory,
           TerminalLaunchConfiguration.isUsableDirectory(reportedWorkingDirectory)
        {
            return reportedWorkingDirectory
        }
        if TerminalLaunchConfiguration.isUsableDirectory(workingDirectory) {
            return workingDirectory
        }
        return NSHomeDirectory()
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
        self.workingDirectory = launchCwd
        // Fast zero-I/O seed on `@MainActor`; `.git` root & branch resolve asynchronously below.
        self.projectName = AgentClassifier.projectName(for: launchCwd, gitRoot: "")
        self.gitBranch = nil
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
            let markUnread = inferredStatus == .waitingInput || (inferredStatus == .idle && self.status == .running)
            self.run.lastLogStatusAt = .now
            self.applyTelemetry(inferredStatus, from: .log, markUnreadWhenUnfocused: markUnread)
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

        refreshProjectInfo(for: launchCwd)
    }

    deinit {
        projectInfoTask?.cancel()
    }

    // MARK: - Lifecycle & Teardown

    public func terminate() {
        guard !hasExited else { return }
        cleanupResources()
    }

    private func cleanupResources() {
        hasExited = true
        run.alerts = AlertLedger()
        presenter?.sessionDidTerminate(self)
        cancelPendingInspections()
        projectInfoTask?.cancel()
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
            scheduleForegroundInspection(delaysMs: [100])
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
        withdrawTabNotifications()
        let clearedUnread = stateMachine.markNotificationsRead()
        let acknowledgedErrors = markSubagentAttentionSeen()
        return clearedUnread || acknowledgedErrors
    }

    /// Records everything subagents currently ask for as already seen, so leaving the tab later
    /// does not announce it again.
    private func markSubagentAttentionSeen() -> Bool {
        run.alerts.markWaitingSubagentsSeen(subagentTracker.nodes.filter(\.isWaitingInput).map(\.id))
        return subagentTracker.acknowledgeErrors()
    }

    private func withdrawTabNotifications() {
        let hasDeliveredBanner = run.alerts.withdrawBanners()
        if hasDeliveredBanner || stateMachine.hasUnreadNotification {
            presenter?.sessionDidClearNotifications(self)
        }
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

    /// Schedules bounded foreground inspection probes. When `preserveLongerSchedule` is `true`,
    /// an existing longer cold-start/retry sequence is preserved rather than cancelled by a
    /// shorter incidental OSC probe.
    public func scheduleForegroundInspection(
        delaysMs: [UInt64],
        preserveLongerSchedule: Bool = false
    ) {
        guard !hasExited else { return }
        inspections.start(delaysMs: delaysMs, keepingLonger: preserveLongerSchedule) { [weak self] isLast in
            guard let self, !self.hasExited else { return true }
            return await self.inspectForeground(isLastAttempt: isLast)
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
            ? retiredTranscriptPaths.union(claimedTranscriptPathsProvider?(id) ?? [])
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

        if let directory = result.workingDirectory, let project = result.project,
           applyProject(project, at: directory)
        {
            changed = true
        }

        if let detectedAgent = inspection.detectedAgent {
            let previousKind = agentKind
            let newPID = inspection.agentPID
            let previousPID = trackedAgentPID
            let transitioningFromShell = (previousKind == .shell)
            let replacedPreviousAgent = (previousPID != nil && newPID != nil && previousPID != newPID)

            if replacedPreviousAgent {
                endCurrentRun()
                stateMachine.replaceAgent()
                run.startTime = inspection.agentStartTime ?? Date()
                run.transcriptSearch.force()
                _ = promptController.reset(in: terminalView, surface: attachedSurface)
                logFollower.reset()
                changed = true
            } else if transitioningFromShell {
                stateMachine.resetRunTelemetry()
                run.startTime = inspection.agentStartTime ?? Date()
                if promptController.reset(in: terminalView, surface: attachedSurface) {
                    changed = true
                }
            } else if run.startTime == nil {
                run.startTime = inspection.agentStartTime ?? sessionCreatedAt
            }

            run.wasLaunchedToResume = inspection.isResumingSession
            if run.adoptSessionID(inspection.resumedSessionID) {
                changed = true
            }

            if stateMachine.setAgentKind(detectedAgent) {
                changed = true
            }

            // Promote any recent OSC 9;4 progress signal emitted right before `libproc` attached.
            if let early = pendingEarlyProgress {
                pendingEarlyProgress = nil
                if early.at.duration(to: ContinuousClock.now) <= Self.earlyProgressPromotionWindow {
                    let progressOutcome = stateMachine.applyProgressReport(
                        state: early.state,
                        isTabSelected: isTabSelected,
                        isAppActive: isApplicationActive,
                        notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
                        notifyWhenCompleted: settings.values.notifyWhenCompleted
                    )
                    handleTransitionOutcome(progressOutcome, notifyChange: false)
                    if progressOutcome.changed { changed = true }
                }
            }

            let titleOutcome = stateMachine.promoteInitialOSCTitleIfNeeded(
                for: detectedAgent,
                isTabSelected: isTabSelected,
                isAppActive: isApplicationActive,
                notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
                notifyWhenCompleted: settings.values.notifyWhenCompleted
            )
            handleTransitionOutcome(titleOutcome, notifyChange: false)
            if titleOutcome.changed { changed = true }

            if let newPID {
                run.pid = newPID
                exitWatcher.watch(pid: newPID) { [weak self] exitedPID in
                    self?.handleWatchedAgentExit(pid: exitedPID)
                }
            }

            if case let .at(path) = result.currentTranscript,
               followRecordedTranscript(at: path, agentKind: detectedAgent)
            {
                changed = true
            }

            // Attach or upgrade transcript watcher (respecting `autoDiscoverTranscriptPrompts`
            // and claimed/retired transcript exclusion).
            if let knownPath = transcriptPath {
                if logFollower.transcriptPath != knownPath || logFollower.agentKind != detectedAgent {
                    startTranscriptWatcherIfNeeded(path: knownPath, agentKind: detectedAgent)
                }
            } else if logFollower.transcriptPath == nil,
                      settings.values.autoDiscoverTranscriptPrompts
            {
                if let discoveredPath = result.discoveredTranscriptPath {
                    let canonicalDiscovered = PathUtils.canonicalPath(discoveredPath)
                    let claimed = claimedTranscriptPathsProvider?(id) ?? []
                    if !canonicalDiscovered.isEmpty
                        && !claimed.contains(canonicalDiscovered)
                        && !retiredTranscriptPaths.contains(canonicalDiscovered)
                    {
                        run.attachTranscript(path: canonicalDiscovered, agentKind: detectedAgent)
                        startTranscriptWatcherIfNeeded(
                            path: canonicalDiscovered,
                            agentKind: detectedAgent
                        )
                        changed = true
                    } else if isFinalDiscoveryAttempt {
                        run.transcriptSearch.recordMiss()
                    }
                } else if result.didAttemptTranscriptDiscovery, isFinalDiscoveryAttempt {
                    run.transcriptSearch.recordMiss()
                }
            }

            if replacedPreviousAgent
                && settings.values.autoDiscoverTranscriptPrompts
                && isMissingTranscript
            {
                scheduleForegroundInspection(delaysMs: [150, 500, 1200, 2500])
            }

            if !stateMachine.hasProgressOwnership && !stateMachine.titleHadActiveSpinner {
                if let inferred = inferStatusFromScreen() {
                    if applyTelemetry(
                        inferred,
                        from: .inferred,
                        markUnreadWhenUnfocused: inferred == .waitingInput,
                        notifyChange: false
                    ) {
                        changed = true
                    }
                    if status == .running {
                        screenMonitor.start(afterMs: 900, isQuickProbe: false)
                    }
                }
            }
        } else if let watchedPID = trackedAgentPID, !result.isWatchedAgentAlive {
            pendingEarlyProgress = nil
            handleWatchedAgentExit(pid: watchedPID)
            return
        } else if triggeredByCommandFinished && launchAgentKind == .shell && (agentKind != .shell || trackedAgentPID != nil) {
            pendingEarlyProgress = nil
            if resetActiveAgentRun(fallbackAgentKind: .shell, clearOSCTitle: true) {
                changed = true
            }
        } else if trackedAgentPID == nil && launchAgentKind == .shell && agentKind != .shell {
            // Only reset when transitioning OUT of an agent run back to plain shell — never wipe
            // shell OSC titles, shell notifications, or in-flight agent startup retries!
            pendingEarlyProgress = nil
            if resetActiveAgentRun(fallbackAgentKind: .shell, clearOSCTitle: true) {
                changed = true
            }
        } else {
            pendingEarlyProgress = nil
        }

        if changed {
            onChange?(self)
        }
    }

    // MARK: - Ending an Agent Run

    /// Forgets everything known about the current agent process and withdraws its alerts.
    /// Callers decide what happens to the status, prompts, and subagents it leaves behind.
    private func endCurrentRun() {
        retireCurrentTranscriptPath()
        screenMonitor.stop()
        withdrawTabNotifications()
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
        if retiredTranscriptPaths.count >= Self.maxRetiredTranscriptPaths {
            retiredTranscriptPaths.removeAll(keepingCapacity: true)
        }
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
        scheduleForegroundInspection(delaysMs: [80])
    }

    // MARK: - Keyboard Submission & Post-Key Feedback

    private func handleWillSubmitReturnKey() {
        guard !hasExited, let surface = attachedSurface else { return }

        if agentKind == .shell {
            promptController.clearPendingSubmittedPrompt()
            return
        }

        let screenTail = surface.readScreenText(fromRow: activeViewportStartRow())
        _ = promptController.recordPendingSubmission(
            fromScreenTail: screenTail,
            agentKind: agentKind,
            anchorRow: currentPromptAnchorRow()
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
            scheduleForegroundInspection(delaysMs: [200])
        } else if trackedAgentPID == nil {
            pendingEarlyProgress = nil
            scheduleForegroundInspection(delaysMs: [150, 500, 1200, 2500])
        } else if run.transcriptSearch.isForced {
            scheduleForegroundInspection(delaysMs: [250, 800, 1800, 3500])
        } else {
            // Any key press may have moved the agent to another conversation, as in a list of them.
            scheduleForegroundInspection(
                delaysMs: run.isTranscriptRecorded ? Self.conversationCheckMs : [150],
                preserveLongerSchedule: true
            )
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
        let text = screenTextProvider?() ?? attachedSurface?.readScreenText(fromRow: activeViewportStartRow())
        return text.flatMap { AgentStatusTelemetry.classifyScreenTail($0, agentKind: agentKind) }
    }

    private func cancelPendingInspections() {
        inspections.cancel()
        screenMonitor.stop()
    }

    // MARK: - Internal Helpers

    @discardableResult
    private func applyTelemetry(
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
            isTabSelected: isTabSelected,
            isAppActive: isApplicationActive,
            notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
            notifyWhenCompleted: settings.values.notifyWhenCompleted
        )
        handleTransitionOutcome(outcome, notifyChange: notifyChange)
        return outcome.changed
    }

    private func handleTransitionOutcome(
        _ outcome: AgentStatusTransitionOutcome,
        notifyChange: Bool
    ) {
        if outcome.shouldStopScreenTurnMonitor {
            screenMonitor.stop()
        }
        if outcome.changed, status == .running,
           isMissingTranscript, settings.values.autoDiscoverTranscriptPrompts
        {
            // An agent that was given its first prompt on the command line creates its log some time
            // into the turn, when no key press or title announces it.
            scheduleForegroundInspection(delaysMs: Self.logSearchDuringTurnMs, preserveLongerSchedule: true)
        }
        dispatchNotificationSideEffects(for: outcome)
        if outcome.changed && notifyChange {
            onChange?(self)
        }
    }

    private func dispatchNotificationSideEffects(for outcome: AgentStatusTransitionOutcome) {
        if outcome.shouldClearDeliveredNotification {
            withdrawTabNotifications()
        }
        if let trigger = outcome.notificationTrigger {
            emitNotification(trigger: trigger, bounceDock: outcome.shouldRequestUserAttention)
        }
    }

    private func notificationCategory(for trigger: AgentNotificationTrigger) -> AlertLedger.Category {
        switch trigger {
        case .completed:
            return .completed
        case let .desktopNotification(title, body):
            return AgentStatusTelemetry.classifyNotification(title: title, body: body) == .idle
                ? .completed
                : .waitingOrAttention
        case .waitingInput, .subagentWaitingInput, .subagentError, .bell:
            return .waitingOrAttention
        }
    }

    private func emitNotification(
        trigger: AgentNotificationTrigger,
        bounceDock: Bool,
        subagentID: String? = nil
    ) {
        if subagentID == nil {
            let category = notificationCategory(for: trigger)
            guard run.alerts.admitTabAlert(category, isBell: trigger == .bell) else { return }
        }

        run.alerts.recordDelivery()
        let payload = AgentNotificationPayload(
            tabID: id,
            subagentID: subagentID,
            tabTitle: displayTitle,
            agentKind: agentKind,
            trigger: trigger,
            isAppActive: isApplicationActive,
            isTabSelected: isTabSelected,
            playSound: settings.values.notificationSoundEnabled,
            bounceDock: bounceDock
        )
        presenter?.session(self, didEmitNotification: payload)
    }

    private func handleSubagentsChanged() {
        guard !hasExited else { return }
        notifyForSubagentAttentionChanges()
        onChange?(self)
    }

    private func notifyForSubagentAttentionChanges() {
        let currentlyWaiting = subagentTracker.nodes.filter(\.isWaitingInput)
        let currentlyErrored = subagentTracker.nodes.filter(\.hasUnseenError)

        let settledIDs = run.alerts.settleSubagents(
            waiting: Set(currentlyWaiting.map(\.id)),
            failed: Set(currentlyErrored.map(\.id))
        )
        for settledID in settledIDs {
            presenter?.session(self, didClearSubagentNotification: settledID)
        }

        guard !isViewedByUser else {
            _ = markSubagentAttentionSeen()
            return
        }
        guard settings.values.notifyWhenWaitingInput else { return }

        for node in currentlyWaiting where run.alerts.announceWaitingSubagent(node.id) {
            let detail = node.displayDetail ?? "Waiting for input"
            emitNotification(
                trigger: .subagentWaitingInput(
                    subagentID: node.id,
                    subagentName: node.name,
                    message: detail
                ),
                bounceDock: !isApplicationActive,
                subagentID: node.id
            )
        }

        for node in currentlyErrored where run.alerts.announceFailedSubagent(node.id) {
            let detail = node.displayDetail ?? "Subagent reported an error"
            emitNotification(
                trigger: .subagentError(
                    subagentID: node.id,
                    subagentName: node.name,
                    message: detail
                ),
                bounceDock: !isApplicationActive,
                subagentID: node.id
            )
        }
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

    private func activeViewportStartRow() -> Int {
        guard let sb = lastScrollbar, sb.total > sb.len else { return 0 }
        return Int(sb.total - sb.len)
    }

    private func currentPromptAnchorRow() -> UInt? {
        guard let sb = lastScrollbar, sb.total > 0 else { return nil }
        if sb.total <= sb.len {
            return 0
        }
        let lead = min(sb.len, 10)
        return UInt(sb.total > lead ? sb.total - lead : 0)
    }

    @discardableResult
    private func updateWorkingDirectoryAsync(
        _ path: String,
        refreshMetadataIfUnchanged: Bool
    ) -> Bool {
        let dirChanged = (workingDirectory != path)
        if dirChanged {
            workingDirectory = path
        }
        if dirChanged || refreshMetadataIfUnchanged {
            refreshProjectInfo(for: path)
        }
        return dirChanged
    }

    private func refreshProjectInfo(for path: String) {
        projectInfoTask?.cancel()
        projectInfoTask = Task { [weak self] in
            let info = await Task.detached(priority: .utility) { ProjectInfo.read(at: path) }.value
            guard !Task.isCancelled, let self, !self.hasExited, self.workingDirectory == path else { return }
            if self.applyProject(info, at: path) {
                self.onChange?(self)
            }
        }
    }

    private func applyProject(_ info: ProjectInfo, at path: String) -> Bool {
        // Whatever is still being read is older than this.
        projectInfoTask?.cancel()
        projectInfoTask = nil

        let changed = workingDirectory != path || projectName != info.name || gitBranch != info.gitBranch
        workingDirectory = path
        projectName = info.name
        gitBranch = info.gitBranch
        return changed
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

// MARK: - libghostty Surface Delegates

extension TerminalSession: TerminalSurfaceLifecycleDelegate {
    public func terminalDidAttachSurface(_ surface: TerminalSurface) {
        attachedSurface = surface
        scheduleForegroundInspection(delaysMs: [200, 700, 1500, 2800])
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

extension TerminalSession: TerminalSurfaceScrollbarDelegate {
    public func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        let previous = lastScrollbar
        lastScrollbar = scrollbar
        // Only treat scrollback growth/resizes as live agent output (ignore user scroll-offset drags).
        let outputDimensionsChanged = (previous == nil)
            || (scrollbar.total != previous?.total)
            || (scrollbar.len != previous?.len)
        if outputDimensionsChanged && agentKind != .shell && status == .running && !stateMachine.hasProgressOwnership {
            screenMonitor.noteOutput()
            screenMonitor.start(afterMs: 600, isQuickProbe: false)
        }
    }
}

extension TerminalSession: TerminalSurfaceProgressReportDelegate {
    public func terminalDidReportProgress(state: TerminalProgressState, percent _: Int?) {
        guard !hasExited else { return }
        guard agentKind != .shell else {
            pendingEarlyProgress = (state, ContinuousClock.now)
            if trackedAgentPID == nil {
                scheduleForegroundInspection(delaysMs: [80, 400], preserveLongerSchedule: true)
            }
            return
        }

        if trackedAgentPID == nil {
            scheduleForegroundInspection(delaysMs: [80, 400], preserveLongerSchedule: true)
        } else if isMissingTranscript,
                  !inspections.isPending,
                  canAttemptTranscriptDiscoveryNow()
        {
            scheduleForegroundInspection(delaysMs: [150], preserveLongerSchedule: true)
        }

        let outcome = stateMachine.applyProgressReport(
            state: state,
            isTabSelected: isTabSelected,
            isAppActive: isApplicationActive,
            notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
            notifyWhenCompleted: settings.values.notifyWhenCompleted
        )
        handleTransitionOutcome(outcome, notifyChange: true)
    }
}

extension TerminalSession: TerminalSurfaceSearchDelegate {
    public func terminalDidStartSearch(needle: String?) {
        promptController.handleSearchStarted(needle: needle)
    }

    public func terminalDidUpdateSearchTotal(_ total: Int?) {
        promptController.handleSearchTotalUpdated(
            total,
            in: terminalView,
            surface: attachedSurface,
            highlightSeconds: settings.values.promptJumpHighlightSeconds
        )
    }

    public func terminalDidUpdateSearchSelected(_: Int?) {}

    public func terminalDidEndSearch() {
        promptController.handleSearchEnded()
    }
}

extension TerminalSession: TerminalSurfaceTitleDelegate {
    public func terminalDidChangeTitle(_ title: String) {
        guard !hasExited else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard oscTitle != trimmed || (agentKind != .shell && agentTitle == nil) else { return }

        if trackedAgentPID == nil {
            scheduleForegroundInspection(delaysMs: [120, 600], preserveLongerSchedule: true)
        } else if agentKind != .shell,
                  isMissingTranscript,
                  !inspections.isPending,
                  canAttemptTranscriptDiscoveryNow()
        {
            scheduleForegroundInspection(delaysMs: [150], preserveLongerSchedule: true)
        }

        let outcome = stateMachine.applyTitle(
            trimmed,
            allowShellProgramsToSetTitle: settings.values.allowProgramsToSetTitle,
            hasTrackedAgent: trackedAgentPID != nil,
            isTabSelected: isTabSelected,
            isAppActive: isApplicationActive,
            notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
            notifyWhenCompleted: settings.values.notifyWhenCompleted
        )
        handleTransitionOutcome(outcome, notifyChange: true)
    }
}

extension TerminalSession: TerminalSurfacePwdDelegate {
    public func terminalDidChangeWorkingDirectory(_ path: String) {
        guard !hasExited else { return }
        guard TerminalLaunchConfiguration.isUsableDirectory(path) else { return }
        reportedWorkingDirectory = path
        if updateWorkingDirectoryAsync(path, refreshMetadataIfUnchanged: true) {
            onChange?(self)
        }
        if trackedAgentPID == nil {
            scheduleForegroundInspection(delaysMs: [100], preserveLongerSchedule: true)
        }
    }
}

extension TerminalSession: TerminalSurfaceCommandFinishedDelegate {
    public func terminalDidFinishCommand(exitCode _: Int?, durationNanos _: UInt64) {
        pendingEarlyProgress = nil
        pendingCommandFinishedReset = true
        scheduleForegroundInspection(delaysMs: [40])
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

extension TerminalSession: TerminalSurfaceBellDelegate {
    public func terminalDidRingBell() {
        guard !hasExited else { return }

        if agentKind != .shell {
            if !stateMachine.hasProgressOwnership,
               let inferred = inferStatusFromScreen(),
               inferred == .waitingInput || inferred == .idle
            {
                let didChange = applyTelemetry(
                    inferred,
                    from: .inferred,
                    notification: inferred == .waitingInput ? "Waiting for input" : nil,
                    markUnreadWhenUnfocused: true
                )
                if didChange || inferred == .idle {
                    return
                }
            }

            if status == .waitingInput {
                return
            }

            if !stateMachine.hasProgressOwnership && status == .running {
                if applyTelemetry(
                    .waitingInput,
                    from: .inferred,
                    notification: "Attention requested",
                    markUnreadWhenUnfocused: true
                ) {
                    return
                }
            }
        }

        if !isViewedByUser, settings.values.notifyWhenWaitingInput {
            emitNotification(trigger: .bell, bounceDock: !isApplicationActive)
        }
    }
}

extension TerminalSession: TerminalSurfaceDesktopNotificationDelegate {
    public func terminalDidRequestDesktopNotification(title: String, body: String) {
        guard !hasExited else { return }
        let summary = [title, body]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
        guard !summary.isEmpty else { return }

        if trackedAgentPID == nil {
            scheduleForegroundInspection(delaysMs: [80], preserveLongerSchedule: true)
        }

        let outcome = stateMachine.applyDesktopNotification(
            title: title,
            body: body,
            summary: summary,
            hasTrackedAgent: trackedAgentPID != nil,
            isTabSelected: isTabSelected,
            isAppActive: isApplicationActive,
            notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
            notifyWhenCompleted: settings.values.notifyWhenCompleted
        )
        handleTransitionOutcome(outcome, notifyChange: true)
    }
}

extension TerminalSession: TerminalSurfaceClipboardConfirmationDelegate {
    public func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        guard !hasExited, let presenter else {
            request.respond(allow: false)
            return
        }
        presenter.session(self, requestClipboardConfirmation: request)
    }
}

extension TerminalSession: TerminalSurfaceOpenURLHandlingDelegate {
    public func terminalShouldHandleOpenURL(_ url: String, kind _: TerminalOpenURLKind) -> Bool {
        guard !hasExited,
              let target = URL(string: url),
              let scheme = target.scheme?.lowercased()
        else { return true }

        guard scheme == "http" || scheme == "https" || scheme == "mailto" else {
            // Block disallowed URL schemes (`file://`, `javascript:`, etc.) explicitly.
            return true
        }
        guard let presenter else {
            return false
        }
        presenter.session(self, openExternalURL: target)
        return true
    }
}

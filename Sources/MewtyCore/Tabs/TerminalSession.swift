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
    private static let activeTurnMonitorBackoffThreshold: Duration = .seconds(180)
    private static let maxRetiredTranscriptPaths = 32

    private struct BackgroundInspectionInput: Sendable {
        let foregroundPID: pid_t
        let watchedPID: pid_t?
        let currentWorkingDirectory: String
        let shouldAttemptDiscovery: Bool
        let excludedTranscriptPaths: Set<String>
        let claudeConfigDir: String
        let codexHomeDir: String
        let sessionCreatedAt: Date
        let existingAgentStartTime: Date?
        let existingIsResuming: Bool
        let existingSessionID: String?
    }

    struct BackgroundInspectionPayload: Sendable {
        let inspection: ForegroundInspection?
        let isWatchedAgentAlive: Bool
        let resolvedWorkingDirectory: String?
        let resolvedProjectName: String?
        let resolvedGitBranch: String?
        let discoveredTranscriptPath: String?
        let didAttemptTranscriptDiscovery: Bool
    }

    public let id: UUID
    public let terminalView: MewtyTerminalView
    public let subagentTracker = SubagentTracker()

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
        set { subagentTracker.setExpanded(newValue, userInitiated: true) }
    }

    public var foregroundPID: pid_t? {
        terminalView.foregroundPid
    }

    public var ttyName: String? {
        terminalView.ttyName
    }

    public var activeSurfaceForTesting: TerminalSurface? {
        attachedSurface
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

    private weak var attachedSurface: TerminalSurface?
    private var lastScrollbar: TerminalScrollbar?
    private var titleOverride: String?
    private var reportedWorkingDirectory: String?
    private var pendingCommandFinishedReset = false
    private var suppressSubagentChangeNotification = false
    private var retiredTranscriptPaths: Set<String> = []
    private var pendingEarlyProgress: (state: TerminalProgressState, at: ContinuousClock.Instant)?
    private var isTerminating = false

    private var inspectionGeneration: UInt64 = 0
    private var activeInspectionEndDeadline: ContinuousClock.Instant?
    private var turnMonitorGeneration: UInt64 = 0
    private var directoryMetadataGeneration: UInt64 = 0
    private nonisolated(unsafe) var pendingInspectTask: Task<Void, Never>?
    private nonisolated(unsafe) var turnMonitorTask: Task<Void, Never>?
    private nonisolated(unsafe) var directoryMetadataTask: Task<Void, Never>?
    private var lastScrollbarActivityAt: ContinuousClock.Instant?

    private var isApplicationActive: Bool {
        isAppActiveProvider()
    }

    private var isViewedByUser: Bool {
        isTabSelected && isApplicationActive
    }

    private var isMissingTranscript: Bool {
        run.transcriptPath == nil && subagentTracker.watchedMainTranscriptPath == nil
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
        if !hasExited && !isTerminating {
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

        subagentTracker.onSubagentsChanged = { [weak self] in
            guard let self,
                  !self.hasExited,
                  !self.isTerminating,
                  !self.suppressSubagentChangeNotification
            else { return }
            self.notifyForSubagentAttentionChanges()
            self.onChange?(self)
        }
        subagentTracker.onPromptsDiscovered = { [weak self] entries in
            guard let self, !self.hasExited, !self.isTerminating else { return }
            if self.mergePromptEntries(entries) {
                self.onChange?(self)
            }
        }
        subagentTracker.onSessionStatusFromLog = { [weak self] inferredStatus in
            guard let self, !self.hasExited, !self.isTerminating, self.agentKind != .shell else { return }
            let markUnread = inferredStatus == .waitingInput || (inferredStatus == .idle && self.status == .running)
            self.run.lastLogStatusAt = .now
            self.applyTelemetry(inferredStatus, from: .log, markUnreadWhenUnfocused: markUnread)
            // Approval prompts never reach the log, so watch the screen for the rest of the turn.
            if self.status == .running {
                self.startScreenTurnMonitor(initialDelayMs: 900, requireIdleHysteresis: true)
            }
        }
        subagentTracker.onSessionTitleFromLog = { [weak self] title, origin in
            guard let self, !self.hasExited, !self.isTerminating, self.agentKind != .shell else { return }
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

        scheduleDirectoryMetadataRefresh(for: launchCwd)
    }

    deinit {
        pendingInspectTask?.cancel()
        turnMonitorTask?.cancel()
        directoryMetadataTask?.cancel()
    }

    // MARK: - Lifecycle & Teardown

    public func terminate() {
        guard !hasExited, !isTerminating else { return }
        cleanupResources()
    }

    private func cleanupResources() {
        isTerminating = true
        hasExited = true
        run.alerts = AlertLedger()
        presenter?.sessionDidTerminate(self)
        cancelPendingInspections()
        directoryMetadataGeneration &+= 1
        directoryMetadataTask?.cancel()
        directoryMetadataTask = nil
        promptController.cancelTasks()
        exitWatcher.stop()
        subagentTracker.stopAsync()
        attachedSurface = nil
        terminalView.onWillSubmitReturnKey = nil
        terminalView.onSubmitReturnKey = nil
        terminalView.onPostKeyDown = nil
        terminalView.setSurfaceVisible(false)
        terminalView.delegate = nil
        terminalView.controller = nil
    }

    public func syncTranscriptDiscoverySetting() {
        guard !hasExited, !isTerminating else { return }
        if !settings.values.autoDiscoverTranscriptPrompts {
            stateMachine.forgetLoggedTurn()
            if subagentTracker.watchedMainTranscriptPath != nil {
                subagentTracker.stopAsync()
            }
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
        if notify {
            subagentTracker.setExpanded(expanded, userInitiated: true)
        } else {
            withSubagentNotificationsSuppressed {
                subagentTracker.setExpanded(expanded, userInitiated: true)
            }
        }
    }

    public func currentProcessTree() -> [ProcessDescriptor] {
        guard !hasExited, !isTerminating else { return [] }
        return ProcessInspector.collectProcessTree(
            foregroundPID: foregroundPID,
            trackedAgentPID: trackedAgentPID
        )
    }

    // MARK: - Prompt & Subagent Quick Jump

    @discardableResult
    public func jumpToPrompt(id promptID: String) -> Bool {
        guard !hasExited, !isTerminating else { return false }
        return promptController.jumpToPrompt(
            id: promptID,
            in: terminalView,
            surface: attachedSurface,
            settings: settings.values
        )
    }

    @discardableResult
    public func jumpToSubagent(id subagentID: String) -> Bool {
        guard !hasExited, !isTerminating else { return false }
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
        guard !hasExited, !isTerminating, !delaysMs.isEmpty else { return }

        let totalMs = delaysMs.reduce(UInt64(0), +)
        let candidateEnd = ContinuousClock.now.advanced(by: .milliseconds(Int64(totalMs)))
        if preserveLongerSchedule,
           pendingInspectTask != nil,
           let existingEnd = activeInspectionEndDeadline,
           existingEnd > candidateEnd
        {
            return
        }

        inspectionGeneration &+= 1
        let generation = inspectionGeneration
        pendingInspectTask?.cancel()
        activeInspectionEndDeadline = candidateEnd

        pendingInspectTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.inspectionGeneration == generation {
                    self.pendingInspectTask = nil
                    self.activeInspectionEndDeadline = nil
                }
            }
            for (index, waitMs) in delaysMs.enumerated() {
                if waitMs > 0 {
                    try? await Task.sleep(nanoseconds: waitMs * 1_000_000)
                }
                guard !Task.isCancelled,
                      let self,
                      !self.hasExited,
                      !self.isTerminating,
                      self.inspectionGeneration == generation
                else { return }

                guard let fg = self.foregroundPID else { continue }
                let input = self.makeBackgroundInspectionInput(foregroundPID: fg)
                let consumeCommandFinished = self.pendingCommandFinishedReset

                let payload = await Task.detached(priority: .utility) {
                    Self.performBackgroundInspection(input)
                }.value

                guard !Task.isCancelled,
                      !self.hasExited,
                      !self.isTerminating,
                      self.inspectionGeneration == generation
                else { return }

                if consumeCommandFinished {
                    self.pendingCommandFinishedReset = false
                }
                let isFinalAttempt = (index == delaysMs.count - 1)
                self.applyForegroundInspection(
                    payload,
                    triggeredByCommandFinished: consumeCommandFinished,
                    isFinalDiscoveryAttempt: isFinalAttempt
                )

                // Keep retrying until both the agent PID is tracked AND (if auto-discover is on)
                // a transcript is bound, preventing premature cold-start bailout before `.jsonl` creation.
                let needsTranscript = self.settings.values.autoDiscoverTranscriptPrompts
                    && self.isMissingTranscript
                if self.trackedAgentPID != nil && !needsTranscript {
                    return
                }
            }
        }
    }

    /// Public entry point for deterministic telemetry simulation tests.
    @discardableResult
    public func applySimulatedScreenTail(_ screenTail: String) -> Bool {
        guard !hasExited, !isTerminating, agentKind != .shell else { return false }
        guard !stateMachine.hasProgressOwnership else { return false }
        guard let inferred = AgentStatusTelemetry.classifyScreenTail(screenTail, agentKind: agentKind) else {
            return false
        }
        return applyTelemetry(inferred, from: .inferred, markUnreadWhenUnfocused: inferred == .waitingInput)
    }

    // MARK: - Background Inspection Core & Application

    private func makeBackgroundInspectionInput(foregroundPID: pid_t) -> BackgroundInspectionInput {
        let shouldAttemptDiscovery = isMissingTranscript && canAttemptTranscriptDiscoveryNow()
        var excludedPaths = shouldAttemptDiscovery
            ? (claimedTranscriptPathsProvider?(id) ?? [])
            : []
        if shouldAttemptDiscovery && !retiredTranscriptPaths.isEmpty {
            excludedPaths.formUnion(retiredTranscriptPaths)
        }
        let settingsValues = settings.values
        return BackgroundInspectionInput(
            foregroundPID: foregroundPID,
            watchedPID: trackedAgentPID,
            currentWorkingDirectory: workingDirectory,
            shouldAttemptDiscovery: shouldAttemptDiscovery,
            excludedTranscriptPaths: excludedPaths,
            claudeConfigDir: settingsValues.claudeConfigDir,
            codexHomeDir: settingsValues.codexHomeDir,
            sessionCreatedAt: sessionCreatedAt,
            existingAgentStartTime: run.startTime,
            existingIsResuming: run.isResuming,
            existingSessionID: sessionID
        )
    }

    private nonisolated static func performBackgroundInspection(
        _ input: BackgroundInspectionInput
    ) -> BackgroundInspectionPayload {
        let inspection = ProcessInspector.inspectForeground(pgidOrPID: input.foregroundPID)
        let isWatchedAlive = input.watchedPID.map { ProcessInspector.isProcessAlive(pid: $0) } ?? false

        guard let inspection else {
            return BackgroundInspectionPayload(
                inspection: nil,
                isWatchedAgentAlive: isWatchedAlive,
                resolvedWorkingDirectory: nil,
                resolvedProjectName: nil,
                resolvedGitBranch: nil,
                discoveredTranscriptPath: nil,
                didAttemptTranscriptDiscovery: false
            )
        }

        let resolvedCwd: String?
        let resolvedProject: String?
        let resolvedBranch: String?
        let effectiveCwd: String
        if let cwd = inspection.workingDirectory, TerminalLaunchConfiguration.isUsableDirectory(cwd) {
            let meta = resolveDirectoryMetadata(for: cwd)
            resolvedCwd = cwd
            resolvedProject = meta.projectName
            resolvedBranch = meta.gitBranch
            effectiveCwd = cwd
        } else {
            resolvedCwd = nil
            resolvedProject = nil
            resolvedBranch = nil
            effectiveCwd = input.currentWorkingDirectory
        }

        var discoveredPath: String?
        var attemptedDiscovery = false
        if let detectedAgent = inspection.detectedAgent, input.shouldAttemptDiscovery {
            attemptedDiscovery = true
            let resuming = inspection.isResumingSession || input.existingIsResuming
            let startReference = inspection.agentStartTime ?? input.existingAgentStartTime ?? input.sessionCreatedAt
            let minDate: Date? = resuming ? nil : startReference.addingTimeInterval(-3.0)
            let context = TranscriptDiscoveryContext(
                workingDirectory: effectiveCwd,
                sessionID: inspection.resumedSessionID ?? input.existingSessionID,
                claudeConfigDir: input.claudeConfigDir,
                codexHomeDir: input.codexHomeDir,
                excludedTranscriptPaths: input.excludedTranscriptPaths,
                minimumModificationDate: minDate,
                minimumCreationDate: minDate,
                isResuming: resuming
            )
            discoveredPath = AgentLogAdapterRegistry.discoverLatestTranscript(
                agentKind: detectedAgent,
                context: context
            )?.path
        }

        return BackgroundInspectionPayload(
            inspection: inspection,
            isWatchedAgentAlive: isWatchedAlive,
            resolvedWorkingDirectory: resolvedCwd,
            resolvedProjectName: resolvedProject,
            resolvedGitBranch: resolvedBranch,
            discoveredTranscriptPath: discoveredPath,
            didAttemptTranscriptDiscovery: attemptedDiscovery
        )
    }

    func applyForegroundInspection(
        _ payload: BackgroundInspectionPayload,
        triggeredByCommandFinished: Bool,
        isFinalDiscoveryAttempt: Bool = true
    ) {
        guard !hasExited, !isTerminating else { return }

        guard let inspection = payload.inspection else {
            if let watchedPID = trackedAgentPID, !payload.isWatchedAgentAlive {
                handleWatchedAgentExit(pid: watchedPID)
            }
            return
        }

        var changed = false

        if let cwd = payload.resolvedWorkingDirectory,
           let nextProject = payload.resolvedProjectName
        {
            if applyWorkingDirectoryMetadata(path: cwd, projectName: nextProject, gitBranch: payload.resolvedGitBranch) {
                changed = true
            }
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
                withSubagentNotificationsSuppressed {
                    subagentTracker.reset()
                }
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

            // Attach or upgrade transcript watcher (respecting `autoDiscoverTranscriptPrompts`
            // and claimed/retired transcript exclusion).
            if let knownPath = transcriptPath {
                if subagentTracker.watchedMainTranscriptPath != knownPath
                    || subagentTracker.watchedAgentKind != detectedAgent
                {
                    startTranscriptWatcherIfNeeded(path: knownPath, agentKind: detectedAgent)
                }
            } else if subagentTracker.watchedMainTranscriptPath == nil,
                      settings.values.autoDiscoverTranscriptPrompts
            {
                if let discoveredPath = payload.discoveredTranscriptPath {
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
                } else if payload.didAttemptTranscriptDiscovery, isFinalDiscoveryAttempt {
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
                        startScreenTurnMonitor(initialDelayMs: 900, requireIdleHysteresis: true)
                    }
                }
            }
        } else if let watchedPID = trackedAgentPID, !payload.isWatchedAgentAlive {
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
        stopScreenTurnMonitor()
        withdrawTabNotifications()
        run = AgentRun()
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
            let hadNodes = !subagentTracker.nodes.isEmpty
            withSubagentNotificationsSuppressed {
                subagentTracker.reset()
            }
            if hadNodes {
                changed = true
            }
        } else if subagentTracker.markAllFinishedAndStopWatchers(notify: false) {
            changed = true
        }
        return changed
    }

    private func handleWatchedAgentExit(pid: pid_t) {
        guard !hasExited, !isTerminating, trackedAgentPID == pid else { return }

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
        guard !hasExited, !isTerminating, let surface = attachedSurface else { return }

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
                    startScreenTurnMonitor(initialDelayMs: 180, requireIdleHysteresis: false)
                } else if let submitted, !submitted.isEmpty, !AgentStatusTelemetry.isExitCommand(submitted) {
                    if applyTelemetry(.running, from: .inferred, markUnreadWhenUnfocused: false, notifyChange: false) {
                        changed = true
                    }
                    startScreenTurnMonitor(initialDelayMs: 900, requireIdleHysteresis: true)
                } else {
                    startScreenTurnMonitor(initialDelayMs: 200, requireIdleHysteresis: false)
                }
            }

            let isExitInput = submitted.map(AgentStatusTelemetry.isExitCommand) ?? false
            if !isExitInput {
                if let submitted, Self.isInteractiveResumeCommand(submitted) {
                    run.awaitResumedTranscript()
                    // Detach any prior transcript so discovery can re-bind the resumed session.
                    if !isMissingTranscript {
                        retireCurrentTranscriptPath()
                        run.detachTranscript()
                        _ = promptController.reset(in: terminalView, surface: attachedSurface)
                        withSubagentNotificationsSuppressed {
                            subagentTracker.reset()
                        }
                        stateMachine.forgetLoggedTurn()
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
            scheduleForegroundInspection(delaysMs: [150], preserveLongerSchedule: true)
        }
    }

    private func handlePostKeyDown(_ event: NSEvent) {
        guard !hasExited, !isTerminating, agentKind != .shell else { return }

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
                startScreenTurnMonitor(initialDelayMs: 180, requireIdleHysteresis: false)
            } else if status == .running && isInterruption {
                startScreenTurnMonitor(initialDelayMs: 250, requireIdleHysteresis: false)
            }
        }
    }

    // MARK: - Unified Screen Turn Monitor

    private func startScreenTurnMonitor(initialDelayMs: UInt64, requireIdleHysteresis: Bool) {
        guard !hasExited, !isTerminating, agentKind != .shell else { return }
        guard !stateMachine.hasProgressOwnership else { return }

        // Reuse an active monitor, and never let a hysteresis restart clobber a fast Esc/Ctrl+C probe.
        if turnMonitorTask != nil && requireIdleHysteresis {
            return
        }

        turnMonitorGeneration &+= 1
        let monitorGeneration = turnMonitorGeneration
        turnMonitorTask?.cancel()
        let backoffThreshold = ContinuousClock.now.advanced(by: Self.activeTurnMonitorBackoffThreshold)

        turnMonitorTask = Task { @MainActor [weak self] in
            if initialDelayMs > 0 {
                try? await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
            }

            // Right after the user interrupts or answers, an idle screen is believed immediately.
            var isQuickProbe = !requireIdleHysteresis
            var quickProbeAttempts = 0
            var idleConfirmation = ScreenIdleConfirmation()
            var intervalMs: UInt64 = 1_200

            while !Task.isCancelled {
                guard let session = self else { return }
                guard session.turnMonitorGeneration == monitorGeneration,
                      !session.hasExited,
                      !session.isTerminating,
                      session.agentKind != .shell,
                      !session.stateMachine.hasProgressOwnership
                else {
                    if session.turnMonitorGeneration == monitorGeneration {
                        session.turnMonitorTask = nil
                    }
                    return
                }

                // Skip screen read right in the middle of an active output burst.
                if let lastScroll = session.lastScrollbarActivityAt,
                   lastScroll.duration(to: ContinuousClock.now) < .milliseconds(350)
                {
                    idleConfirmation.reset()
                    intervalMs = 1_200
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    continue
                }

                switch session.inferStatusFromScreen() {
                case .waitingInput:
                    session.applyTelemetry(.waitingInput, from: .inferred, markUnreadWhenUnfocused: true)

                case .running:
                    idleConfirmation.reset()
                    isQuickProbe = false
                    if session.status != .running {
                        session.applyTelemetry(.running, from: .inferred, markUnreadWhenUnfocused: false)
                    }

                case .idle:
                    if session.status == .running && !session.stateMachine.canInferTurnEnd {
                        isQuickProbe = false
                    }
                    if isQuickProbe {
                        session.applyTelemetry(.idle, from: .inferred, markUnreadWhenUnfocused: false)
                    } else if session.stateMachine.authority == .none,
                              idleConfirmation.confirm(
                                  isTurnOpenInLog: session.stateMachine.loggedTurn == .open,
                                  lastLogStatusAt: session.run.lastLogStatusAt
                              )
                    {
                        session.stateMachine.forgetLoggedTurn()
                        session.applyTelemetry(.idle, from: .inferred, markUnreadWhenUnfocused: true)
                    }

                case nil:
                    idleConfirmation.reset()
                }

                // Leaving `.running` stops the monitor from inside `applyTelemetry`.
                guard session.turnMonitorGeneration == monitorGeneration else { return }

                if session.status != .running {
                    quickProbeAttempts += 1
                    guard isQuickProbe, quickProbeAttempts < 2 else {
                        session.stopScreenTurnMonitor()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }

                // For long-running turns (>3 min), drop to a low-cost 8s heartbeat instead of dying
                // permanently and stranding the tab in `.running` / holding sleep prevention forever.
                if ContinuousClock.now >= backoffThreshold {
                    intervalMs = 8_000
                } else if let lastScroll = session.lastScrollbarActivityAt,
                          lastScroll.duration(to: ContinuousClock.now) < .seconds(5)
                {
                    intervalMs = 1_200
                } else {
                    intervalMs = min(5_000, UInt64(Double(intervalMs) * 1.5))
                }
                try? await Task.sleep(nanoseconds: intervalMs * 1_000_000)
            }

            if let session = self, session.turnMonitorGeneration == monitorGeneration {
                session.turnMonitorTask = nil
            }
        }
    }

    private func inferStatusFromScreen() -> AgentStatus? {
        let text = screenTextProvider?() ?? attachedSurface?.readScreenText(fromRow: activeViewportStartRow())
        return text.flatMap { AgentStatusTelemetry.classifyScreenTail($0, agentKind: agentKind) }
    }

    private func stopScreenTurnMonitor() {
        turnMonitorGeneration &+= 1
        turnMonitorTask?.cancel()
        turnMonitorTask = nil
    }

    private func cancelPendingInspections() {
        inspectionGeneration &+= 1
        pendingInspectTask?.cancel()
        pendingInspectTask = nil
        activeInspectionEndDeadline = nil
        stopScreenTurnMonitor()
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
            stopScreenTurnMonitor()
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

    private func withSubagentNotificationsSuppressed(_ body: () -> Void) {
        let previous = suppressSubagentChangeNotification
        suppressSubagentChangeNotification = true
        defer { suppressSubagentChangeNotification = previous }
        body()
    }

    private func startTranscriptWatcherIfNeeded(
        path: String,
        agentKind: AgentKind
    ) {
        guard !hasExited, !isTerminating, !path.isEmpty else { return }
        guard settings.values.autoDiscoverTranscriptPrompts else { return }
        subagentTracker.watchMainTranscript(
            path: path,
            agentKind: agentKind,
            extractPrompts: true
        )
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
            scheduleDirectoryMetadataRefresh(for: path)
        }
        return dirChanged
    }

    private func scheduleDirectoryMetadataRefresh(for path: String) {
        directoryMetadataGeneration &+= 1
        let generation = directoryMetadataGeneration
        directoryMetadataTask?.cancel()

        directoryMetadataTask = Task { @MainActor [weak self] in
            let meta = await Task.detached(priority: .utility) {
                Self.resolveDirectoryMetadata(for: path)
            }.value

            guard !Task.isCancelled,
                  let self,
                  !self.hasExited,
                  !self.isTerminating,
                  self.directoryMetadataGeneration == generation,
                  self.workingDirectory == path
            else { return }

            self.directoryMetadataTask = nil
            if self.applyWorkingDirectoryMetadata(
                path: path,
                projectName: meta.projectName,
                gitBranch: meta.gitBranch
            ) {
                self.onChange?(self)
            }
        }
    }

    @discardableResult
    private func applyWorkingDirectoryMetadata(
        path: String,
        projectName nextProject: String,
        gitBranch nextBranch: String?
    ) -> Bool {
        // Cancel any stale in-flight directory metadata task when authoritative metadata arrives.
        directoryMetadataGeneration &+= 1
        directoryMetadataTask?.cancel()
        directoryMetadataTask = nil

        let dirChanged = workingDirectory != path
        let projectChanged = projectName != nextProject
        let branchChanged = gitBranch != nextBranch
        workingDirectory = path
        projectName = nextProject
        gitBranch = nextBranch
        return dirChanged || projectChanged || branchChanged
    }

    private nonisolated static func resolveDirectoryMetadata(
        for path: String
    ) -> (projectName: String, gitBranch: String?) {
        let gitInfo = GitInfoReader.read(for: path)
        let project = AgentClassifier.projectName(for: path, gitRoot: gitInfo?.rootPath ?? "")
        return (project, gitInfo?.branch)
    }

    private static func isInteractiveResumeCommand(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "/resume"
            || lower.hasPrefix("/resume ")
            || lower == "/continue"
            || lower.hasPrefix("/continue ")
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
        subagentTracker.stopAsync()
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
            lastScrollbarActivityAt = ContinuousClock.now
            startScreenTurnMonitor(initialDelayMs: 600, requireIdleHysteresis: true)
        }
    }
}

extension TerminalSession: TerminalSurfaceProgressReportDelegate {
    public func terminalDidReportProgress(state: TerminalProgressState, percent _: Int?) {
        guard !hasExited, !isTerminating else { return }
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
                  pendingInspectTask == nil,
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
        guard !hasExited, !isTerminating else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard oscTitle != trimmed || (agentKind != .shell && agentTitle == nil) else { return }

        if trackedAgentPID == nil {
            scheduleForegroundInspection(delaysMs: [120, 600], preserveLongerSchedule: true)
        } else if agentKind != .shell,
                  isMissingTranscript,
                  pendingInspectTask == nil,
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
        guard !hasExited, !isTerminating else { return }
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
        guard !isTerminating else { return }
        let exitedHandler = onExited
        cleanupResources()
        exitedHandler?(self)
    }
}

extension TerminalSession: TerminalSurfaceBellDelegate {
    public func terminalDidRingBell() {
        guard !hasExited, !isTerminating else { return }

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
        guard !hasExited, !isTerminating else { return }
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
        guard !hasExited, !isTerminating, let presenter else {
            request.respond(allow: false)
            return
        }
        presenter.session(self, requestClipboardConfirmation: request)
    }
}

extension TerminalSession: TerminalSurfaceOpenURLHandlingDelegate {
    public func terminalShouldHandleOpenURL(_ url: String, kind _: TerminalOpenURLKind) -> Bool {
        guard !hasExited, !isTerminating,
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

import AppKit
import Darwin
import Foundation
import GhosttyTerminal

/// Slim coordinator owning one `MewtyTerminalView` (`libghostty` `.exec` surface),
/// delegating launch config, status state-fusion, shell autocomplete, prompt history / L1
/// subagent scrollback navigation, and host UI presentation to dedicated collaborators.
@MainActor
public final class TerminalSession: NSObject, TabSessionProviding {
    private static let negativeDiscoveryCooldownSeconds: TimeInterval = 2.0
    private static let exitDiscoverySuppressionSeconds: TimeInterval = 3.0
    private static let earlyProgressPromotionWindow: Duration = .seconds(2)
    private static let maxTurnMonitorDuration: Duration = .seconds(600)

    private struct BackgroundInspectionPayload: Sendable {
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
    public private(set) var trackedAgentPID: pid_t?
    public private(set) var sessionID: String?
    public private(set) var transcriptPath: String?
    public private(set) var isResumingSession: Bool = false
    public var isTabSelected: Bool = false
    public private(set) var hasExited: Bool = false

    public var onChange: ((any TabSessionProviding) -> Void)?
    public var onExited: ((any TabSessionProviding) -> Void)?
    public weak var presenter: (any TerminalSessionPresenter)?
    public var claimedTranscriptPathsProvider: ((UUID) -> Set<String>)?

    public var agentKind: AgentKind { stateMachine.agentKind }
    public var status: AgentStatus { stateMachine.status }
    public var oscTitle: String? { stateMachine.oscTitle }
    public var agentTitle: String? { stateMachine.agentTitle }
    public var latestNotification: String? { stateMachine.latestNotification }
    public var hasUnreadNotification: Bool { stateMachine.hasUnreadNotification }
    public var promptHistory: [PromptHistoryEntry] { promptController.entries }
    public var subagents: [SubagentNode] { subagentTracker.nodes }

    public var isSubagentTreeExpanded: Bool {
        get { subagentTracker.isExpanded }
        set { subagentTracker.setExpanded(newValue, userInitiated: true) }
    }

    public var foregroundPID: pid_t? {
        terminalView.foregroundPid
    }

    /// Backwards-compatible alias for `foregroundPID`.
    public var foregroundPid: pid_t? {
        foregroundPID
    }

    public var ttyName: String? {
        terminalView.ttyName
    }

    /// Exposes the attached Ghostty surface for internal/test geometry verification.
    public var activeSurfaceForTesting: TerminalSurface? {
        attachedSurface
    }

    private let launchAgentKind: AgentKind
    private let settings: MewtySettings
    private let themeManager: ThemeManager
    private let completionDatabase: CompletionDatabase
    private let sessionCreatedAt: Date
    private let exitWatcher = ProcessExitWatcher()
    private let promptController = PromptHistoryController()
    private var autocompleteController: ShellAutocompleteController!
    private var stateMachine: AgentSessionStateMachine

    private weak var attachedSurface: TerminalSurface?
    private var lastScrollbar: TerminalScrollbar?
    private var titleOverride: String?
    private var reportedWorkingDirectory: String?
    private var activeAgentStartTime: Date?
    private var lastTranscriptDiscoveryMissAt: Date?
    private var suppressTranscriptDiscoveryUntil: Date?
    private var forceNextTranscriptDiscovery = false
    private var pendingCommandFinishedReset = false
    private var suppressSubagentChangeNotification = false
    private var awaitingNewSessionAfterEnd = false
    private var lastEndedSessionID: String?
    private var lastEndedTranscriptPath: String?
    private var retiredTranscriptPaths: Set<String> = []
    private var notifiedWaitingSubagentIDs: Set<String> = []
    private var pendingEarlyProgress: (state: TerminalProgressState, at: ContinuousClock.Instant)?
    private var isTerminating = false

    private var inspectionGeneration: UInt64 = 0
    private var turnMonitorGeneration: UInt64 = 0
    private var directoryMetadataGeneration: UInt64 = 0
    private nonisolated(unsafe) var pendingInspectTask: Task<Void, Never>?
    private nonisolated(unsafe) var turnMonitorTask: Task<Void, Never>?
    private nonisolated(unsafe) var directoryMetadataTask: Task<Void, Never>?
    private var turnMonitorRequiresIdleHysteresis = true
    private var lastScrollbarActivityAt: ContinuousClock.Instant?

    private var isApplicationActive: Bool {
        NSApp?.isActive ?? false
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

    /// Explicit user or recipe title override (`nil` when using live/auto titles).
    public var customTitle: String? {
        guard let titleOverride, !titleOverride.isEmpty else { return nil }
        return titleOverride
    }

    /// Updates or clears the user-defined tab title override.
    /// Passing `nil` or whitespace restores dynamic agent/OSC/project titles.
    public func setCustomTitle(_ title: String?) {
        let resolved = Self.sanitizedTitleOverride(title)
        guard titleOverride != resolved else { return }
        titleOverride = resolved
        if !hasExited && !isTerminating {
            onChange?(self)
        }
    }

    private static func sanitizedTitleOverride(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Tab and stage header title:
    /// 1. Explicit user/recipe override
    /// 2. Live agent-returned OSC 0/2 title (cleaned of redundant leading spinner glyphs)
    /// 3. Shell program OSC 0/2 title when `Programs Can Set the Title` is enabled
    /// 4. Project name (with `· agent` tag when an agent is active without a custom title yet)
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
        socketPath: String? = nil,
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared,
        completionDatabase: CompletionDatabase = .shared,
        presenter: (any TerminalSessionPresenter)? = nil,
        claimedTranscriptPathsProvider: ((UUID) -> Set<String>)? = nil
    ) {
        self.id = id
        self.settings = settings
        self.themeManager = themeManager
        self.completionDatabase = completionDatabase
        self.presenter = presenter
        self.claimedTranscriptPathsProvider = claimedTranscriptPathsProvider
        self.sessionCreatedAt = Date()

        let launchCwd = TerminalLaunchConfiguration.resolveInitialDirectory(profile.workingDirectory)
        let metadata = Self.resolveDirectoryMetadata(for: launchCwd)
        self.workingDirectory = launchCwd
        self.projectName = metadata.projectName
        self.gitBranch = metadata.gitBranch
        self.launchAgentKind = profile.agentKind
        self.stateMachine = AgentSessionStateMachine(agentKind: profile.agentKind, status: .idle)
        self.titleOverride = Self.sanitizedTitleOverride(profile.titleOverride)

        let view = MewtyTerminalView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        self.terminalView = view

        super.init()

        self.autocompleteController = ShellAutocompleteController(
            terminalView: view,
            settings: settings,
            themeManager: themeManager,
            completionDatabase: completionDatabase,
            contextProvider: { [weak self] in
                guard let self else { return nil }
                return ShellAutocompleteController.SessionContext(
                    isAlive: !self.hasExited && !self.isTerminating,
                    agentKind: self.agentKind,
                    trackedAgentPID: self.trackedAgentPID,
                    foregroundPID: self.foregroundPID,
                    workingDirectory: self.workingDirectory,
                    surface: self.attachedSurface,
                    activeViewportStartRow: self.activeViewportStartRow(),
                    isScrolledIntoHistory: self.isScrolledIntoHistory
                )
            }
        )

        view.delegate = self
        view.onWillSubmitReturnKey = { [weak self] in
            self?.handleWillSubmitReturnKey()
        }
        view.onSubmitReturnKey = { [weak self] in
            self?.handleSubmitReturnKey()
        }
        view.onInterceptKeyDown = { [weak self] event in
            self?.autocompleteController.handleKeyIntercept(event) ?? false
        }
        view.onPostKeyDown = { [weak self] event in
            self?.handlePostKeyDown(event)
        }
        view.onShouldClearAutocomplete = { [weak self] in
            self?.clearAutocompleteUI()
        }

        subagentTracker.onSubagentsChanged = { [weak self] in
            guard let self,
                  !self.hasExited,
                  !self.isTerminating,
                  !self.suppressSubagentChangeNotification
            else { return }
            self.notifyForNewlyWaitingSubagents()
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
            self.applyTelemetry(inferredStatus, markUnreadWhenUnfocused: markUnread)
        }
        subagentTracker.onSessionTitleFromLog = { [weak self] title, origin in
            guard let self, !self.hasExited, !self.isTerminating, self.agentKind != .shell else { return }
            if self.stateMachine.applyLogTitle(title, isInitialReplay: origin == .initialReplay) {
                self.onChange?(self)
            }
        }

        let initialSettings = settings.values
        completionDatabase.bootstrapIfNeeded(
            skipSecrets: initialSettings.skipSecretsEnabled,
            includeHistory: initialSettings.onDeviceLearningEnabled
        )

        view.configuration = TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: launchCwd,
            envVars: TerminalLaunchConfiguration.surfaceEnvironment(
                tabID: id,
                socketPath: socketPath,
                settings: initialSettings
            ),
            command: TerminalLaunchConfiguration.resolvedLaunchCommand(
                profile: profile,
                settings: initialSettings
            )
        )
        view.controller = runtime.controller
    }

    deinit {
        pendingInspectTask?.cancel()
        turnMonitorTask?.cancel()
        directoryMetadataTask?.cancel()
    }

    // MARK: - Lifecycle & Teardown

    /// Host-initiated teardown (closing tab/window). Suppresses spontaneous `onExited` callback.
    public func terminate() {
        guard !hasExited, !isTerminating else { return }
        cleanupResources()
    }

    private func cleanupResources() {
        isTerminating = true
        hasExited = true
        notifiedWaitingSubagentIDs.removeAll()
        presenter?.sessionDidClearNotifications(self)
        cancelPendingInspections()
        directoryMetadataGeneration &+= 1
        directoryMetadataTask?.cancel()
        directoryMetadataTask = nil
        autocompleteController?.teardown()
        promptController.cancelTasks()
        exitWatcher.stop()
        subagentTracker.stop()
        attachedSurface = nil
        terminalView.onWillSubmitReturnKey = nil
        terminalView.onSubmitReturnKey = nil
        terminalView.onInterceptKeyDown = nil
        terminalView.onPostKeyDown = nil
        terminalView.onShouldClearAutocomplete = nil
        terminalView.setSurfaceVisible(false)
        terminalView.delegate = nil
        terminalView.controller = nil
    }

    /// Synchronizes kqueue transcript watching whenever the user toggles
    /// `Auto-Discover Session Transcripts` in Settings while this session is open.
    public func syncTranscriptDiscoverySetting() {
        guard !hasExited, !isTerminating else { return }
        if !settings.values.autoDiscoverTranscriptPrompts {
            if subagentTracker.watchedMainTranscriptPath != nil {
                subagentTracker.stopAsync()
            }
            return
        }

        guard agentKind != .shell || transcriptPath != nil else { return }
        if let knownPath = transcriptPath {
            startTranscriptWatcherIfNeeded(path: knownPath, agentKind: agentKind)
        } else if subagentTracker.watchedMainTranscriptPath == nil {
            lastTranscriptDiscoveryMissAt = nil
            suppressTranscriptDiscoveryUntil = nil
            forceNextTranscriptDiscovery = true
            scheduleForegroundInspection(delaysMs: [100])
        }
    }

    public func clearAutocompleteUI() {
        autocompleteController?.clearUI()
    }

    public func markNotificationsRead() {
        markNotificationsRead(notify: true)
    }

    public func markNotificationsRead(notify: Bool) {
        presenter?.sessionDidClearNotifications(self)
        guard stateMachine.markNotificationsRead() else { return }
        if notify {
            onChange?(self)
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

    /// On-demand process tree snapshot for the right Details Panel `Info` tab (zero polling).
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

    // MARK: - Hook Event Fusion (Highest Priority Signal)

    public func applyHookEvent(_ event: HookEvent) {
        guard !hasExited, !isTerminating else { return }

        var changed = false

        if let incomingAgent = event.agent, incomingAgent != .shell {
            if stateMachine.setAgentKind(incomingAgent) {
                changed = true
            }
        }

        if let cwd = event.cwd, TerminalLaunchConfiguration.isUsableDirectory(cwd) {
            if updateWorkingDirectoryAsync(cwd, refreshMetadataIfUnchanged: false) {
                changed = true
            }
        }

        // Cross-session isolation: if a DIFFERENT non-nil sessionID or canonical transcriptPath
        // arrives in this tab — OR a fresh session starts after `SessionEnd` (e.g. Claude `/clear`) —
        // reset prior session subagents, prompts, agentTitle, and BOTH identity fields BEFORE binding.
        let normalizedSessionID = Self.nonEmptyTrimmed(event.sessionID)
        let normalizedTranscriptPath: String? = Self.nonEmptyTrimmed(event.transcriptPath).map { raw in
            let canonical = PathUtils.canonicalPath(raw)
            return canonical.isEmpty ? raw : canonical
        }
        let existingCanonicalTranscript: String? = transcriptPath.flatMap { raw in
            guard !raw.isEmpty else { return nil }
            let canonical = PathUtils.canonicalPath(raw)
            return canonical.isEmpty ? raw : canonical
        }

        if event.event != .sessionEnd {
            let matchesEndedSession = awaitingNewSessionAfterEnd
                && ((normalizedSessionID != nil && normalizedSessionID == lastEndedSessionID)
                    || (normalizedTranscriptPath != nil && normalizedTranscriptPath == lastEndedTranscriptPath))
            let startingFreshAfterSessionEnd = awaitingNewSessionAfterEnd
                && !matchesEndedSession
                && (normalizedSessionID != nil
                    || normalizedTranscriptPath != nil
                    || event.prompt != nil
                    || event.event == .running
                    || event.event == .idle)

            let switchingSession = startingFreshAfterSessionEnd
                || (normalizedSessionID != nil && sessionID != nil && sessionID != normalizedSessionID)
                || (normalizedTranscriptPath != nil && existingCanonicalTranscript != nil && existingCanonicalTranscript != normalizedTranscriptPath)

            if switchingSession {
                if let oldPath = existingCanonicalTranscript {
                    retiredTranscriptPaths.insert(oldPath)
                }
                if let endedPath = lastEndedTranscriptPath {
                    retiredTranscriptPaths.insert(endedPath)
                }
                withSubagentNotificationsSuppressed {
                    subagentTracker.reset()
                }
                if promptController.reset() {
                    changed = true
                }
                if stateMachine.clearAgentTitle() {
                    changed = true
                }
                sessionID = nil
                transcriptPath = nil
                activeAgentStartTime = Date()
                lastTranscriptDiscoveryMissAt = nil
                suppressTranscriptDiscoveryUntil = nil
                forceNextTranscriptDiscovery = false
                awaitingNewSessionAfterEnd = false
                lastEndedSessionID = nil
                lastEndedTranscriptPath = nil
                changed = true
            }

            // Do not re-bind identity or re-start transcript watchers for late trailing events
            // belonging to the session that just emitted `SessionEnd` (preserves `/clear` isolation).
            if !matchesEndedSession {
                if let sid = normalizedSessionID {
                    if sessionID != sid {
                        sessionID = sid
                        changed = true
                    }
                    if subagentTracker.bindSession(id: sid, notify: false) {
                        changed = true
                    }
                }

                if let path = normalizedTranscriptPath {
                    retiredTranscriptPaths.remove(path)
                    if existingCanonicalTranscript != path || transcriptPath != path {
                        transcriptPath = path
                        lastTranscriptDiscoveryMissAt = nil
                        suppressTranscriptDiscoveryUntil = nil
                        forceNextTranscriptDiscovery = false
                        changed = true
                    }
                    startTranscriptWatcherIfNeeded(path: path, agentKind: agentKind)
                } else if transcriptPath == nil,
                          agentKind == .agy,
                          let sid = sessionID,
                          !sid.contains("/"),
                          !sid.contains("..")
                {
                    let derived = PathUtils.canonicalPath(
                        AgyLogAdapter.transcriptURL(forConversationID: sid).path
                    )
                    if !derived.isEmpty && !retiredTranscriptPaths.contains(derived) {
                        transcriptPath = derived
                        lastTranscriptDiscoveryMissAt = nil
                        suppressTranscriptDiscoveryUntil = nil
                        forceNextTranscriptDiscovery = false
                        changed = true
                        startTranscriptWatcherIfNeeded(path: derived, agentKind: .agy)
                    }
                } else if let knownPath = transcriptPath,
                          agentKind != .shell,
                          subagentTracker.watchedAgentKind != agentKind
                {
                    // Upgrade a previously `.shell`-bound transcript watcher once the real agent kind arrives.
                    startTranscriptWatcherIfNeeded(path: knownPath, agentKind: agentKind)
                }
            }
        }

        // Capture real user prompt delivered by Claude `UserPromptSubmit` or custom agent hook.
        if agentKind != .shell,
           let prompt = event.prompt,
           !prompt.isEmpty,
           !PromptTranscriptReader.isInternalNoisePrompt(prompt, agentKind: agentKind)
        {
            let entry = PromptHistoryEntry(
                text: prompt,
                timestamp: Date(),
                source: .hook,
                anchorRow: currentPromptAnchorRow(),
                agentKind: agentKind
            )
            if mergePromptEntries([entry]) {
                changed = true
            }
        }

        let outcome = stateMachine.applyHookEvent(
            event,
            isTabSelected: isTabSelected,
            isAppActive: isApplicationActive,
            notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
            notifyWhenCompleted: settings.values.notifyWhenCompleted
        )
        if outcome.changed {
            changed = true
        }
        if outcome.shouldStopZeroHookTurnTracking {
            stopZeroHookTurnMonitor()
        }
        dispatchNotificationSideEffects(for: outcome)

        switch event.event {
        case .sessionEnd:
            awaitingNewSessionAfterEnd = true
            lastEndedSessionID = sessionID ?? normalizedSessionID
            let endedTranscript = existingCanonicalTranscript ?? normalizedTranscriptPath
            lastEndedTranscriptPath = endedTranscript
            if let endedTranscript {
                retiredTranscriptPaths.insert(endedTranscript)
            }
            sessionID = nil
            transcriptPath = nil
            lastTranscriptDiscoveryMissAt = nil
            suppressTranscriptDiscoveryUntil = nil
            forceNextTranscriptDiscovery = false
            if subagentTracker.applyHookEvent(event, notify: false) {
                changed = true
            }
        case .subagentStart, .subagentStop:
            if subagentTracker.applyHookEvent(event, notify: false) {
                changed = true
            }
        case .running, .waitingInput, .idle:
            break
        }

        // Ensure kqueue NOTE_EXIT is attached to the active agent process even if a Hook
        // was the very first signal observed for this run.
        if trackedAgentPID == nil, event.event != .sessionEnd {
            scheduleForegroundInspection(delaysMs: [50])
        }

        if changed {
            onChange?(self)
        }
    }

    // MARK: - Event-Driven Off-MainActor Foreground Process Inspection

    public func scheduleForegroundInspection(delayMs: UInt64 = 150, followUpDelayMs: UInt64? = nil) {
        var delays: [UInt64] = [delayMs]
        if let followUpDelayMs {
            delays.append(followUpDelayMs)
        }
        scheduleForegroundInspection(delaysMs: delays)
    }

    public func scheduleForegroundInspection(delaysMs: [UInt64]) {
        guard !hasExited, !isTerminating, !delaysMs.isEmpty else { return }

        inspectionGeneration &+= 1
        let generation = inspectionGeneration
        pendingInspectTask?.cancel()

        pendingInspectTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.inspectionGeneration == generation {
                    self.pendingInspectTask = nil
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
                let watchedPID = self.trackedAgentPID
                let currentWD = self.workingDirectory
                let existingTranscript = self.transcriptPath
                let alreadyWatchingTranscript = (self.subagentTracker.watchedMainTranscriptPath != nil)
                let shouldAttemptDiscovery = !alreadyWatchingTranscript
                    && existingTranscript == nil
                    && self.canAttemptTranscriptDiscoveryNow()
                var excludedPaths = shouldAttemptDiscovery
                    ? (self.claimedTranscriptPathsProvider?(self.id) ?? [])
                    : []
                if shouldAttemptDiscovery && !self.retiredTranscriptPaths.isEmpty {
                    excludedPaths.formUnion(self.retiredTranscriptPaths)
                }
                let settingsValues = self.settings.values
                let claudeConfigDir = settingsValues.claudeConfigDir
                let codexHomeDir = settingsValues.codexHomeDir
                let sessionCreated = self.sessionCreatedAt
                let existingAgentStart = self.activeAgentStartTime
                let existingIsResuming = self.isResumingSession
                let existingSessionID = self.sessionID
                let consumeCommandFinished = self.pendingCommandFinishedReset

                let payload = await Task.detached(priority: .utility) {
                    Self.performBackgroundInspection(
                        foregroundPID: fg,
                        watchedPID: watchedPID,
                        currentWorkingDirectory: currentWD,
                        shouldAttemptDiscovery: shouldAttemptDiscovery,
                        excludedTranscriptPaths: excludedPaths,
                        claudeConfigDir: claudeConfigDir,
                        codexHomeDir: codexHomeDir,
                        sessionCreatedAt: sessionCreated,
                        existingAgentStartTime: existingAgentStart,
                        existingIsResuming: existingIsResuming,
                        existingSessionID: existingSessionID
                    )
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

                let discoveryDone = self.subagentTracker.watchedMainTranscriptPath != nil
                    || !self.forceNextTranscriptDiscovery
                if (index > 0 || delaysMs.count > 1), self.trackedAgentPID != nil, discoveryDone {
                    return
                }
            }
        }
    }

    /// Runs a single synchronous `libproc` + Git + transcript check and fuses the result
    /// into tab state (retained for synchronous callers and deterministic tests).
    public func inspectForegroundNow(triggeredByCommandFinished: Bool = false) {
        guard !hasExited, !isTerminating else { return }
        let effectiveCommandFinished = triggeredByCommandFinished || pendingCommandFinishedReset
        pendingCommandFinishedReset = false

        guard let fg = foregroundPID else { return }
        let shouldAttemptDiscovery = subagentTracker.watchedMainTranscriptPath == nil
            && transcriptPath == nil
            && canAttemptTranscriptDiscoveryNow()
        var excludedPaths = shouldAttemptDiscovery
            ? (claimedTranscriptPathsProvider?(id) ?? [])
            : []
        if shouldAttemptDiscovery && !retiredTranscriptPaths.isEmpty {
            excludedPaths.formUnion(retiredTranscriptPaths)
        }
        let settingsValues = settings.values

        let payload = Self.performBackgroundInspection(
            foregroundPID: fg,
            watchedPID: trackedAgentPID,
            currentWorkingDirectory: workingDirectory,
            shouldAttemptDiscovery: shouldAttemptDiscovery,
            excludedTranscriptPaths: excludedPaths,
            claudeConfigDir: settingsValues.claudeConfigDir,
            codexHomeDir: settingsValues.codexHomeDir,
            sessionCreatedAt: sessionCreatedAt,
            existingAgentStartTime: activeAgentStartTime,
            existingIsResuming: isResumingSession,
            existingSessionID: sessionID
        )
        applyForegroundInspection(payload, triggeredByCommandFinished: effectiveCommandFinished)
    }

    /// Public entry point for deterministic telemetry simulation tests (no hooks required).
    @discardableResult
    public func applySimulatedScreenTail(_ screenTail: String) -> Bool {
        guard !hasExited, !isTerminating, agentKind != .shell else { return false }
        guard !stateMachine.hasProgressOrHookOwnership else { return false }
        guard let inferred = AgentStatusTelemetry.classifyScreenTail(screenTail, agentKind: agentKind) else {
            return false
        }
        return applyTelemetry(inferred, markUnreadWhenUnfocused: inferred == .waitingInput)
    }

    // MARK: - Background Inspection Core & Application

    private nonisolated static func performBackgroundInspection(
        foregroundPID: pid_t,
        watchedPID: pid_t?,
        currentWorkingDirectory: String,
        shouldAttemptDiscovery: Bool,
        excludedTranscriptPaths: Set<String>,
        claudeConfigDir: String,
        codexHomeDir: String,
        sessionCreatedAt: Date,
        existingAgentStartTime: Date?,
        existingIsResuming: Bool,
        existingSessionID: String? = nil
    ) -> BackgroundInspectionPayload {
        let inspection = ProcessInspector.inspectForeground(pgidOrPID: foregroundPID)
        let isWatchedAlive: Bool
        if let watchedPID {
            isWatchedAlive = ProcessInspector.isProcessAlive(pid: watchedPID)
        } else {
            isWatchedAlive = false
        }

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
            effectiveCwd = currentWorkingDirectory
        }

        var discoveredPath: String?
        var attemptedDiscovery = false
        if let detectedAgent = inspection.detectedAgent, shouldAttemptDiscovery {
            attemptedDiscovery = true
            let resuming = inspection.isResumingSession || existingIsResuming
            let startReference = inspection.agentStartTime ?? existingAgentStartTime ?? sessionCreatedAt
            let minDate: Date? = resuming ? nil : startReference.addingTimeInterval(-3.0)
            let context = TranscriptDiscoveryContext(
                workingDirectory: effectiveCwd,
                sessionID: inspection.resumedSessionID ?? existingSessionID,
                claudeConfigDir: claudeConfigDir,
                codexHomeDir: codexHomeDir,
                excludedTranscriptPaths: excludedTranscriptPaths,
                minimumModificationDate: minDate,
                minimumCreationDate: minDate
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

    private func applyForegroundInspection(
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
                if let prevPath = transcriptPath, !prevPath.isEmpty {
                    let canonicalPrev = PathUtils.canonicalPath(prevPath)
                    if !canonicalPrev.isEmpty {
                        retiredTranscriptPaths.insert(canonicalPrev)
                    }
                }
                stateMachine.resetTelemetryFlagsForNewAgentRun(clearAgentTitle: true)
                stopZeroHookTurnMonitor()
                sessionID = nil
                transcriptPath = nil
                lastTranscriptDiscoveryMissAt = nil
                suppressTranscriptDiscoveryUntil = nil
                awaitingNewSessionAfterEnd = false
                lastEndedSessionID = nil
                lastEndedTranscriptPath = nil
                forceNextTranscriptDiscovery = true
                activeAgentStartTime = inspection.agentStartTime ?? Date()
                _ = promptController.reset()
                withSubagentNotificationsSuppressed {
                    subagentTracker.reset()
                }
                changed = true
            } else if transitioningFromShell {
                stateMachine.resetTelemetryFlagsForNewAgentRun(clearAgentTitle: false)
                activeAgentStartTime = inspection.agentStartTime ?? Date()
                if promptController.reset() {
                    changed = true
                }
            } else if activeAgentStartTime == nil {
                activeAgentStartTime = inspection.agentStartTime ?? sessionCreatedAt
            }

            if inspection.isResumingSession != isResumingSession {
                isResumingSession = inspection.isResumingSession
            }

            if stateMachine.setAgentKind(detectedAgent) {
                changed = true
            }

            // Promote any recent OSC 9;4 progress signal emitted right before `libproc` attached.
            if let early = pendingEarlyProgress {
                pendingEarlyProgress = nil
                if early.at.duration(to: ContinuousClock.now) <= Self.earlyProgressPromotionWindow,
                   !stateMachine.hasHookOwnership
                {
                    let progressOutcome = stateMachine.applyProgressReport(
                        state: early.state,
                        isTabSelected: isTabSelected,
                        isAppActive: isApplicationActive,
                        notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
                        notifyWhenCompleted: settings.values.notifyWhenCompleted
                    )
                    if progressOutcome.changed { changed = true }
                    if progressOutcome.shouldStopZeroHookTurnTracking { stopZeroHookTurnMonitor() }
                    dispatchNotificationSideEffects(for: progressOutcome)
                }
            }

            let titleOutcome = stateMachine.promoteInitialOSCTitleIfNeeded(
                for: detectedAgent,
                isTabSelected: isTabSelected,
                isAppActive: isApplicationActive,
                notifyWhenWaitingInput: settings.values.notifyWhenWaitingInput,
                notifyWhenCompleted: settings.values.notifyWhenCompleted
            )
            if titleOutcome.changed { changed = true }
            if titleOutcome.shouldStopZeroHookTurnTracking { stopZeroHookTurnMonitor() }
            if titleOutcome.shouldStartZeroHookTurnObserver {
                startZeroHookTurnMonitor(initialDelayMs: 900, requireIdleHysteresis: true)
            }
            dispatchNotificationSideEffects(for: titleOutcome)

            if let newPID {
                trackedAgentPID = newPID
                exitWatcher.watch(pid: newPID) { [weak self] exitedPID in
                    self?.handleWatchedAgentExit(pid: exitedPID)
                }
            }

            // Attach or upgrade transcript watcher (respecting `autoDiscoverTranscriptPrompts`
            // and claimed transcript exclusion across open tabs).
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
                        transcriptPath = canonicalDiscovered
                        lastTranscriptDiscoveryMissAt = nil
                        suppressTranscriptDiscoveryUntil = nil
                        forceNextTranscriptDiscovery = false
                        startTranscriptWatcherIfNeeded(
                            path: canonicalDiscovered,
                            agentKind: detectedAgent
                        )
                        changed = true
                    } else if isFinalDiscoveryAttempt {
                        lastTranscriptDiscoveryMissAt = Date()
                        forceNextTranscriptDiscovery = false
                    }
                } else if payload.didAttemptTranscriptDiscovery, isFinalDiscoveryAttempt {
                    lastTranscriptDiscoveryMissAt = Date()
                    forceNextTranscriptDiscovery = false
                }
            }

            if replacedPreviousAgent
                && settings.values.autoDiscoverTranscriptPrompts
                && subagentTracker.watchedMainTranscriptPath == nil
                && transcriptPath == nil
            {
                scheduleForegroundInspection(delaysMs: [150, 500, 1200, 2500])
            }

            // Zero-hook initial screen inspection when no stronger signal owns the session.
            if !stateMachine.hasProgressOrHookOwnership && !stateMachine.titleHadActiveSpinner {
                if let tail = attachedSurface?.readScreenText(fromRow: activeViewportStartRow()),
                   let inferred = AgentStatusTelemetry.classifyScreenTail(tail, agentKind: detectedAgent)
                {
                    if applyTelemetry(
                        inferred,
                        markUnreadWhenUnfocused: inferred == .waitingInput,
                        notifyChange: false
                    ) {
                        changed = true
                    }
                    if inferred == .running {
                        startZeroHookTurnMonitor(initialDelayMs: 900, requireIdleHysteresis: true)
                    }
                }
            }
        } else if let watchedPID = trackedAgentPID, !payload.isWatchedAgentAlive {
            pendingEarlyProgress = nil
            handleWatchedAgentExit(pid: watchedPID)
            return
        } else if triggeredByCommandFinished && launchAgentKind == .shell {
            pendingEarlyProgress = nil
            if resetActiveAgentRun(fallbackAgentKind: .shell, clearOSCTitle: true) {
                changed = true
            }
        } else if trackedAgentPID == nil && launchAgentKind == .shell && !stateMachine.hasHookOwnership {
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

    // MARK: - Unified Agent Run Reset & Exit Handling

    @discardableResult
    private func resetActiveAgentRun(fallbackAgentKind: AgentKind, clearOSCTitle: Bool) -> Bool {
        cancelPendingInspections()
        exitWatcher.stop()
        trackedAgentPID = nil
        activeAgentStartTime = nil
        isResumingSession = false
        sessionID = nil
        transcriptPath = nil
        lastTranscriptDiscoveryMissAt = nil
        suppressTranscriptDiscoveryUntil = nil
        awaitingNewSessionAfterEnd = false
        lastEndedSessionID = nil
        lastEndedTranscriptPath = nil
        retiredTranscriptPaths.removeAll()
        pendingEarlyProgress = nil
        forceNextTranscriptDiscovery = false
        promptController.clearPendingSubmittedPrompt()
        autocompleteController?.resetShellVerification()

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
        clearAutocompleteUI()
        guard !hasExited, !isTerminating, let surface = attachedSurface else { return }
        let screenTail = surface.readScreenText(fromRow: activeViewportStartRow())

        // Plain shell tabs feed on-device autocomplete learning only — never pollute
        // the Agent Prompts panel with shell commands (`cd`, `ls`, `git`, etc.).
        if agentKind == .shell {
            promptController.clearPendingSubmittedPrompt()
            if autocompleteController.isForegroundInteractiveShell(),
               let screenTail,
               let shellCmd = PromptHistoryController.extractInputPrompt(
                   fromScreenTail: screenTail,
                   agentKind: .shell
               )
            {
                let settingsValues = settings.values
                completionDatabase.recordCommand(
                    shellCmd,
                    onDeviceLearningEnabled: settingsValues.onDeviceLearningEnabled,
                    skipSecretsEnabled: settingsValues.skipSecretsEnabled
                )
            }
            return
        }

        // For coding agents, record only an internal submission hint (for exit detection,
        // zero-hook turn monitoring, and fallback row anchoring). Visible prompt history
        // comes strictly from authoritative Hook and JSONL transcript events.
        _ = promptController.recordPendingSubmission(
            fromScreenTail: screenTail,
            agentKind: agentKind,
            anchorRow: currentPromptAnchorRow()
        )
    }

    private func handleSubmitReturnKey() {
        autocompleteController.resetShellVerification()
        let submitted = promptController.consumePendingSubmittedPrompt()

        if agentKind == .shell {
            stateMachine.recordTitleBeforeCommand()
        } else {
            var changed = stateMachine.markNotificationsRead()

            if !stateMachine.hasProgressOrHookOwnership {
                if status == .waitingInput {
                    startZeroHookTurnMonitor(initialDelayMs: 180, requireIdleHysteresis: false)
                } else if let submitted, !submitted.isEmpty, !AgentStatusTelemetry.isExitCommand(submitted) {
                    if applyTelemetry(.running, markUnreadWhenUnfocused: false, notifyChange: false) {
                        changed = true
                    }
                    startZeroHookTurnMonitor(initialDelayMs: 900, requireIdleHysteresis: true)
                } else {
                    startZeroHookTurnMonitor(initialDelayMs: 200, requireIdleHysteresis: false)
                }
            }

            let isExitInput = submitted.map(AgentStatusTelemetry.isExitCommand) ?? false
            if !isExitInput {
                if let submitted, Self.isInteractiveResumeCommand(submitted) {
                    isResumingSession = true
                }
                suppressTranscriptDiscoveryUntil = nil
                if settings.values.autoDiscoverTranscriptPrompts
                    && subagentTracker.watchedMainTranscriptPath == nil
                    && transcriptPath == nil
                {
                    forceNextTranscriptDiscovery = true
                }
            }

            if changed {
                onChange?(self)
            }
        }

        let isExitingAgent = agentKind != .shell && (submitted.map(AgentStatusTelemetry.isExitCommand) ?? false)
        // Bounded cold-start / post-Return inspection (runs off-MainActor).
        if isExitingAgent {
            // Suppress transcript discovery briefly while exiting so a dying agent never attaches
            // a foreign log, while self-healing cleanly if the user cancels the exit prompt.
            forceNextTranscriptDiscovery = false
            suppressTranscriptDiscoveryUntil = Date().addingTimeInterval(Self.exitDiscoverySuppressionSeconds)
            scheduleForegroundInspection(delaysMs: [200])
        } else if trackedAgentPID == nil {
            pendingEarlyProgress = nil
            scheduleForegroundInspection(delaysMs: [150, 500, 1200, 2500])
        } else if forceNextTranscriptDiscovery {
            scheduleForegroundInspection(delaysMs: [250, 800, 1800, 3500])
        } else {
            scheduleForegroundInspection(delaysMs: [150])
        }
    }

    private func handlePostKeyDown(_ event: NSEvent) {
        guard !hasExited, !isTerminating else { return }

        if agentKind != .shell {
            clearAutocompleteUI()
            if hasUnreadNotification {
                markNotificationsRead()
            }
            if !stateMachine.hasProgressOrHookOwnership {
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let isEsc = (event.keyCode == KeyCode.escape)
                let isCtrlC = modifiers.contains(.control)
                    && event.charactersIgnoringModifiers?.lowercased() == "c"
                if status == .waitingInput {
                    startZeroHookTurnMonitor(initialDelayMs: 180, requireIdleHysteresis: false)
                } else if status == .running && (isEsc || isCtrlC) {
                    startZeroHookTurnMonitor(initialDelayMs: 250, requireIdleHysteresis: false)
                }
            }
            return
        }

        autocompleteController.handlePostKey(event)
    }

    // MARK: - Unified Bounded Zero-Hook Turn Monitor

    /// Single debounced, bounded-lifetime monitor replacing the previous split `screenRecheckTask`
    /// and `activeTurnObserverTask`. Coalesces scrollbar bursts via `lastScrollbarActivityAt`
    /// without spawning tasks per frame and preserves 2-read idle hysteresis during active turns.
    private func startZeroHookTurnMonitor(initialDelayMs: UInt64, requireIdleHysteresis: Bool) {
        guard !hasExited, !isTerminating, agentKind != .shell else { return }
        guard !stateMachine.hasProgressOrHookOwnership else { return }

        // If already monitoring an active turn with hysteresis and caller also wants hysteresis
        // (e.g. scrollbar activity), reuse the active task with zero churn.
        if turnMonitorTask != nil && requireIdleHysteresis && turnMonitorRequiresIdleHysteresis {
            return
        }

        turnMonitorGeneration &+= 1
        let monitorGeneration = turnMonitorGeneration
        turnMonitorTask?.cancel()
        turnMonitorRequiresIdleHysteresis = requireIdleHysteresis
        let deadline = ContinuousClock.now.advanced(by: Self.maxTurnMonitorDuration)

        turnMonitorTask = Task { @MainActor [weak self] in
            if initialDelayMs > 0 {
                try? await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
            }

            var consecutiveIdleReads = 0
            var quickProbeAttempts = 0
            var useHysteresis = requireIdleHysteresis
            var intervalMs: UInt64 = 1_200

            while !Task.isCancelled {
                guard let session = self else { return }
                guard session.turnMonitorGeneration == monitorGeneration,
                      !session.hasExited,
                      !session.isTerminating,
                      session.agentKind != .shell,
                      !session.stateMachine.hasProgressOrHookOwnership,
                      ContinuousClock.now < deadline
                else {
                    if session.turnMonitorGeneration == monitorGeneration {
                        session.turnMonitorTask = nil
                    }
                    return
                }

                // Skip expensive screen read right in the middle of an active scrollbar burst;
                // reset hysteresis & backoff while output is streaming.
                if let lastScroll = session.lastScrollbarActivityAt,
                   lastScroll.duration(to: ContinuousClock.now) < .milliseconds(350)
                {
                    consecutiveIdleReads = 0
                    intervalMs = 1_200
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    continue
                }

                if let tail = session.attachedSurface?.readScreenText(fromRow: session.activeViewportStartRow()),
                   let inferred = AgentStatusTelemetry.classifyScreenTail(tail, agentKind: session.agentKind)
                {
                    switch inferred {
                    case .waitingInput:
                        session.turnMonitorTask = nil
                        session.applyTelemetry(.waitingInput, markUnreadWhenUnfocused: true)
                        return

                    case .idle:
                        if !useHysteresis {
                            session.turnMonitorTask = nil
                            session.applyTelemetry(.idle, markUnreadWhenUnfocused: false)
                            return
                        }
                        consecutiveIdleReads += 1
                        if consecutiveIdleReads >= 2 {
                            session.turnMonitorTask = nil
                            session.applyTelemetry(.idle, markUnreadWhenUnfocused: true)
                            return
                        }

                    case .running:
                        consecutiveIdleReads = 0
                        useHysteresis = true
                        session.turnMonitorRequiresIdleHysteresis = true
                        if session.status != .running {
                            session.applyTelemetry(.running, markUnreadWhenUnfocused: false)
                        }
                    }
                } else {
                    consecutiveIdleReads = 0
                }

                // If we were doing a quick probe while already non-running and it didn't transition,
                // stop cleanly after 2 bounded checks so idle tabs stay at 0% CPU.
                if !useHysteresis && session.status != .running {
                    quickProbeAttempts += 1
                    if quickProbeAttempts >= 2 {
                        session.turnMonitorTask = nil
                        return
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }

                // Gentle exponential backoff when no scrollbar output has occurred recently.
                if let lastScroll = session.lastScrollbarActivityAt,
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

    private func stopZeroHookTurnMonitor() {
        turnMonitorGeneration &+= 1
        turnMonitorTask?.cancel()
        turnMonitorTask = nil
    }

    private func cancelPendingInspections() {
        inspectionGeneration &+= 1
        pendingInspectTask?.cancel()
        pendingInspectTask = nil
        stopZeroHookTurnMonitor()
    }

    // MARK: - Internal Helpers

    @discardableResult
    private func applyTelemetry(
        _ nextStatus: AgentStatus,
        notification: String? = nil,
        markUnreadWhenUnfocused: Bool,
        notifyChange: Bool = true
    ) -> Bool {
        let outcome = stateMachine.applyTelemetryStatus(
            nextStatus,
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
        if outcome.shouldStopZeroHookTurnTracking {
            stopZeroHookTurnMonitor()
        }
        if outcome.shouldStartZeroHookTurnObserver {
            startZeroHookTurnMonitor(initialDelayMs: 900, requireIdleHysteresis: true)
        }
        dispatchNotificationSideEffects(for: outcome)
        if outcome.changed && notifyChange {
            onChange?(self)
        }
    }

    private func dispatchNotificationSideEffects(for outcome: AgentStatusTransitionOutcome) {
        if outcome.shouldClearDeliveredNotification {
            presenter?.sessionDidClearNotifications(self)
        }
        if let trigger = outcome.notificationTrigger {
            emitNotification(trigger: trigger, bounceDock: outcome.shouldRequestUserAttention)
        } else if outcome.shouldRequestUserAttention {
            emitNotification(
                trigger: .waitingInput(message: latestNotification ?? "Waiting for input"),
                bounceDock: true
            )
        }
    }

    private func emitNotification(
        trigger: AgentNotificationTrigger,
        bounceDock: Bool,
        subagentID: String? = nil
    ) {
        let payload = AgentNotificationPayload(
            tabID: id,
            subagentID: subagentID,
            tabTitle: displayTitle,
            agentKind: agentKind,
            trigger: trigger,
            isAppActive: isApplicationActive,
            playSound: settings.values.notificationSoundEnabled,
            bounceDock: bounceDock
        )
        presenter?.session(self, didEmitNotification: payload)
    }

    private func notifyForNewlyWaitingSubagents() {
        let currentlyWaiting = subagentTracker.nodes.filter(\.isWaitingInput)
        let activeWaitingIDs = Set(currentlyWaiting.map(\.id))
        notifiedWaitingSubagentIDs.formIntersection(activeWaitingIDs)

        let isUnfocused = !isTabSelected || !isApplicationActive
        guard settings.values.notifyWhenWaitingInput, isUnfocused else { return }

        for node in currentlyWaiting where notifiedWaitingSubagentIDs.insert(node.id).inserted {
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
    }

    private func canAttemptTranscriptDiscoveryNow() -> Bool {
        guard settings.values.autoDiscoverTranscriptPrompts else {
            return false
        }
        let now = Date()
        if let suppressedUntil = suppressTranscriptDiscoveryUntil, now < suppressedUntil {
            return false
        }
        if forceNextTranscriptDiscovery {
            return true
        }
        guard let lastMiss = lastTranscriptDiscoveryMissAt else {
            return true
        }
        return now.timeIntervalSince(lastMiss) >= Self.negativeDiscoveryCooldownSeconds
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

    private var isScrolledIntoHistory: Bool {
        guard let sb = lastScrollbar, sb.total > sb.len else { return false }
        return sb.offset + sb.len < sb.total
    }

    private func currentPromptAnchorRow() -> UInt? {
        guard let sb = lastScrollbar, sb.total > 0 else { return nil }
        if sb.total <= sb.len {
            return 0
        }
        let lead = min(sb.len, 10)
        return UInt(sb.total > lead ? sb.total - lead : 0)
    }

    /// Updates `workingDirectory` immediately on `@MainActor` (zero disk I/O) and resolves
    /// Git root / branch metadata asynchronously off `@MainActor` via `directoryMetadataTask`.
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
        let dirChanged = workingDirectory != path
        let projectChanged = projectName != nextProject
        let branchChanged = gitBranch != nextBranch
        workingDirectory = path
        projectName = nextProject
        gitBranch = nextBranch
        return dirChanged || projectChanged || branchChanged
    }

    /// Computes Git info ONCE and passes `gitRoot` into `AgentClassifier.projectName`
    /// (eliminating the double 32-level `.git` walk).
    private nonisolated static func resolveDirectoryMetadata(
        for path: String
    ) -> (projectName: String, gitBranch: String?) {
        let gitInfo = GitInfoReader.read(for: path)
        let project = AgentClassifier.projectName(for: path, gitRoot: gitInfo?.rootPath ?? "")
        return (project, gitInfo?.branch)
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    private static func isInteractiveResumeCommand(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "/resume"
            || lower.hasPrefix("/resume ")
            || lower == "/continue"
            || lower.hasPrefix("/continue ")
    }

    // MARK: - Launch Configuration Forwarding Helpers

    public static func surfaceEnvironment(
        tabID: UUID,
        socketPath: String?,
        settings: MewtySettingsValues = MewtySettingsValues()
    ) -> [String: String] {
        TerminalLaunchConfiguration.surfaceEnvironment(
            tabID: tabID,
            socketPath: socketPath,
            settings: settings
        )
    }

    public static func bundledHookBinaryPath() -> String? {
        TerminalLaunchConfiguration.bundledHookBinaryPath()
    }

    public static func resolvedLaunchCommand(
        for profile: TabLaunchProfile,
        settings: MewtySettingsValues = MewtySettingsValues()
    ) -> String? {
        TerminalLaunchConfiguration.resolvedLaunchCommand(
            profile: profile,
            settings: settings
        )
    }

    public static func loginShellPath() -> String {
        TerminalLaunchConfiguration.loginShellPath()
    }
}

// MARK: - libghostty Surface Delegates

extension TerminalSession: TerminalSurfaceLifecycleDelegate {
    public func terminalDidAttachSurface(_ surface: TerminalSurface) {
        attachedSurface = surface
        // Bounded cold-start discovery after PTY startup so directly launched agents attach
        // kqueue NOTE_EXIT even after slower login profiles (e.g. conda init in ~/.zshrc).
        scheduleForegroundInspection(delaysMs: [200, 700, 1500, 2800])
    }

    public func terminalDidDetachSurface() {
        attachedSurface = nil
        cancelPendingInspections()
        autocompleteController?.clearUI()
        promptController.cancelTasks()
        exitWatcher.stop()
        subagentTracker.stop()
    }
}

extension TerminalSession: TerminalSurfaceScrollbarDelegate {
    public func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        lastScrollbar = scrollbar
        if isScrolledIntoHistory {
            clearAutocompleteUI()
        }
        if agentKind != .shell && status == .running && !stateMachine.hasProgressOrHookOwnership {
            lastScrollbarActivityAt = ContinuousClock.now
            startZeroHookTurnMonitor(initialDelayMs: 600, requireIdleHysteresis: true)
        }
    }
}

extension TerminalSession: TerminalSurfaceProgressReportDelegate {
    public func terminalDidReportProgress(state: TerminalProgressState, percent _: Int?) {
        guard !hasExited, !isTerminating else { return }
        // While still classified as `.shell`, do not pollute shell status with `brew`/`cargo`
        // OSC 9;4 reports — buffer briefly and trigger foreground inspection so a fast-starting
        // coding agent promotes its early progress state once `libproc` identifies it.
        guard agentKind != .shell else {
            pendingEarlyProgress = (state, ContinuousClock.now)
            if trackedAgentPID == nil {
                scheduleForegroundInspection(delaysMs: [80, 400])
            }
            return
        }

        if trackedAgentPID == nil {
            scheduleForegroundInspection(delaysMs: [80, 400])
        } else if subagentTracker.watchedMainTranscriptPath == nil,
                  transcriptPath == nil,
                  pendingInspectTask == nil,
                  canAttemptTranscriptDiscoveryNow()
        {
            scheduleForegroundInspection(delaysMs: [150])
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
    public func terminalDidStartSearch(needle _: String?) {}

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
        guard !trimmed.isEmpty, oscTitle != trimmed else { return }

        if trackedAgentPID == nil {
            scheduleForegroundInspection(delaysMs: [120, 600])
        } else if agentKind != .shell,
                  subagentTracker.watchedMainTranscriptPath == nil,
                  transcriptPath == nil,
                  pendingInspectTask == nil,
                  canAttemptTranscriptDiscoveryNow()
        {
            scheduleForegroundInspection(delaysMs: [150])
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
            scheduleForegroundInspection(delaysMs: [100])
        }
    }
}

extension TerminalSession: TerminalSurfaceCommandFinishedDelegate {
    public func terminalDidFinishCommand(exitCode _: Int?, durationNanos _: UInt64) {
        autocompleteController?.resetShellVerification()
        clearAutocompleteUI()
        pendingEarlyProgress = nil
        // Preserve `pendingCommandFinishedReset` across coalesced reschedules so a title
        // change arriving within 40ms never drops the command-finished agent reset.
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

        var requestedAttention = false
        if !stateMachine.hasHookOwnership, agentKind != .shell {
            let previousStatus = status
            if let tail = attachedSurface?.readScreenText(fromRow: activeViewportStartRow()),
               let inferred = AgentStatusTelemetry.classifyScreenTail(tail, agentKind: agentKind)
            {
                if inferred == .waitingInput || inferred == .idle {
                    let changed = applyTelemetry(
                        inferred,
                        notification: inferred == .waitingInput ? "Waiting for input" : nil,
                        markUnreadWhenUnfocused: true
                    )
                    if changed && inferred == .waitingInput && previousStatus != .waitingInput
                        && settings.values.notifyWhenWaitingInput && !isApplicationActive
                    {
                        requestedAttention = true
                    }
                }
            } else if status == .running {
                let changed = applyTelemetry(
                    .waitingInput,
                    notification: "Attention requested",
                    markUnreadWhenUnfocused: true
                )
                if changed && settings.values.notifyWhenWaitingInput && !isApplicationActive {
                    requestedAttention = true
                }
            }
        }

        // Only alert/bounce Dock for background attention when notifications are enabled
        // (never bounce Dock on an already-focused terminal tab).
        if !requestedAttention, !isApplicationActive, settings.values.notifyWhenWaitingInput {
            emitNotification(trigger: .bell, bounceDock: true)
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
            scheduleForegroundInspection(delaysMs: [80])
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

extension TerminalSession: TerminalSurfaceOpenURLDelegate {
    public func terminalDidRequestOpenURL(_ url: String, kind _: TerminalOpenURLKind) {
        guard !hasExited, !isTerminating,
              let target = URL(string: url),
              let scheme = target.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "mailto"
        else { return }
        presenter?.session(self, openExternalURL: target)
    }
}

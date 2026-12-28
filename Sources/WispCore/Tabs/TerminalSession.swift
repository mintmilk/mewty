import AppKit
import Darwin
import Foundation
import GhosttyTerminal

/// Abstraction over a tab session so `TabStore` can be unit-tested without spawning real PTYs.
@MainActor
public protocol TabSessionProviding: AnyObject, Identifiable where ID == UUID {
    var id: UUID { get }
    var workingDirectory: String { get }
    var resolvedWorkingDirectory: String { get }
    var projectName: String { get }
    var gitBranch: String? { get }
    var agentKind: AgentKind { get }
    var status: AgentStatus { get }
    var displayTitle: String { get }
    var ttyName: String? { get }
    var foregroundPid: pid_t? { get }
    var trackedAgentPID: pid_t? { get }
    var sessionID: String? { get }
    var transcriptPath: String? { get }
    var promptHistory: [PromptHistoryEntry] { get }
    var latestNotification: String? { get }
    var hasUnreadNotification: Bool { get }
    var subagents: [SubagentNode] { get }
    var isSubagentTreeExpanded: Bool { get set }
    var hasExited: Bool { get }
    var onChange: ((any TabSessionProviding) -> Void)? { get set }
    var onExited: ((any TabSessionProviding) -> Void)? { get set }
    func applyHookEvent(_ event: HookEvent)
    func markNotificationsRead()
    @discardableResult
    func jumpToPrompt(id: String) -> Bool
    func currentProcessTree() -> [ProcessDescriptor]
    func terminate()
}

/// Owns one `WispTerminalView` (`libghostty` `.exec` surface), event-driven process/CWD
/// discovery (`libproc` + `kqueue NOTE_EXIT`), Hook status fusion, and prompt history quick-jump.
@MainActor
public final class TerminalSession: NSObject, TabSessionProviding {
    private static let maxPromptHistoryCount = 200

    public let id: UUID
    public let terminalView: WispTerminalView

    public private(set) var workingDirectory: String
    public private(set) var projectName: String
    public private(set) var gitBranch: String?
    public private(set) var agentKind: AgentKind
    public private(set) var status: AgentStatus
    public private(set) var oscTitle: String?
    public private(set) var trackedAgentPID: pid_t?
    public private(set) var sessionID: String?
    public private(set) var transcriptPath: String?
    public private(set) var promptHistory: [PromptHistoryEntry] = []
    public private(set) var latestNotification: String?
    public private(set) var hasUnreadNotification: Bool = false
    public private(set) var subagents: [SubagentNode] = []
    public var isSubagentTreeExpanded: Bool = true
    public private(set) var hasExited: Bool = false

    public var onChange: ((any TabSessionProviding) -> Void)?
    public var onExited: ((any TabSessionProviding) -> Void)?

    private let launchAgentKind: AgentKind
    private let exitWatcher = ProcessExitWatcher()
    private let transcriptWatcher = TranscriptPromptWatcher()
    private let autocompleteEngine = ShellAutocompleteEngine()
    private let candidatePanel = AutocompleteCandidatePanel()
    private weak var attachedSurface: TerminalSurface?
    private var lastScrollbar: TerminalScrollbar?
    private var titleOverride: String?
    private var reportedWorkingDirectory: String?
    private var hasActiveHookSignal = false
    private var isTerminating = false
    private var pendingInspectTask: Task<Void, Never>?
    private var followUpInspectTask: Task<Void, Never>?
    private var pendingSearchJumpNeedle: String?
    private var clearSearchHighlightTask: Task<Void, Never>?
    private var autocompleteTask: Task<Void, Never>?
    private var currentInlineSuggestion: AutocompleteCandidate?
    private var lastAutocompleteInputLine: String?
    private var verifiedShellPID: pid_t = 0

    public var foregroundPid: pid_t? {
        terminalView.foregroundPid
    }

    public var ttyName: String? {
        terminalView.ttyName
    }

    /// Exposes the attached Ghostty surface for internal/test geometry verification.
    public var activeSurfaceForTesting: TerminalSurface? {
        attachedSurface
    }

    /// Authoritative CWD for inheriting into new sibling tabs:
    /// kernel `PROC_PIDVNODEPATHINFO` on foreground PID -> OSC 7 -> launch CWD -> home.
    public var resolvedWorkingDirectory: String {
        if let pid = terminalView.foregroundPid,
           let kernelCwd = ProcessInspector.workingDirectory(pid: pid),
           Self.isUsableDirectory(kernelCwd) {
            return kernelCwd
        }
        if let reportedWorkingDirectory, Self.isUsableDirectory(reportedWorkingDirectory) {
            return reportedWorkingDirectory
        }
        if Self.isUsableDirectory(workingDirectory) {
            return workingDirectory
        }
        return NSHomeDirectory()
    }

    /// Minimal Otty-style tab label: Git root or directory basename, plus agent tag when active,
    /// optionally honoring OSC terminal titles when `Programs Can Set the Title` is enabled.
    public var displayTitle: String {
        if let titleOverride, !titleOverride.isEmpty {
            return titleOverride
        }
        if WispSettings.shared.values.allowProgramsToSetTitle,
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
        socketPath: String? = nil
    ) {
        self.id = id
        let launchCwd = Self.resolveInitialDirectory(profile.workingDirectory)
        self.workingDirectory = launchCwd
        self.projectName = AgentClassifier.projectName(for: launchCwd)
        self.gitBranch = GitInfoReader.read(for: launchCwd)?.branch
        self.launchAgentKind = profile.agentKind
        self.agentKind = profile.agentKind
        self.status = profile.agentKind == .shell ? .idle : .running
        self.titleOverride = profile.titleOverride

        let view = WispTerminalView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        self.terminalView = view

        super.init()

        view.delegate = self
        view.onWillSubmitReturnKey = { [weak self] in
            self?.clearAutocompleteUI()
            self?.capturePromptFromVisibleScreen()
        }
        view.onSubmitReturnKey = { [weak self] in
            // Event-driven 1-shot inspection after Enter (with one bounded follow-up in case
            // an agent binary takes a few hundred ms to exec after shell dispatch).
            self?.verifiedShellPID = 0
            self?.lastAutocompleteInputLine = nil
            self?.scheduleForegroundInspection(delayMs: 150, followUpDelayMs: 650)
        }
        view.onInterceptKeyDown = { [weak self] event in
            self?.handleAutocompleteKeyIntercept(event) ?? false
        }
        view.onPostKeyDown = { [weak self] event in
            self?.handleAutocompletePostKey(event)
        }
        view.onShouldClearAutocomplete = { [weak self] in
            self?.clearAutocompleteUI()
        }
        candidatePanel.onSelectCandidate = { [weak self] candidate in
            self?.acceptAutocompleteCandidate(candidate)
        }
        CompletionDatabase.shared.bootstrapIfNeeded()
        view.configuration = TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: launchCwd,
            envVars: Self.surfaceEnvironment(tabID: id, socketPath: socketPath),
            command: Self.resolvedLaunchCommand(for: profile)
        )
        view.controller = runtime.controller
    }

    /// Host-initiated teardown (closing tab/window). Suppresses spontaneous `onExited` callback.
    public func terminate() {
        guard !hasExited, !isTerminating else { return }
        isTerminating = true
        hasExited = true
        cancelPendingInspections()
        clearAutocompleteUI()
        clearSearchHighlightTask?.cancel()
        clearSearchHighlightTask = nil
        exitWatcher.stop()
        transcriptWatcher.stop()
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

    public func clearAutocompleteUI() {
        autocompleteTask?.cancel()
        autocompleteTask = nil
        currentInlineSuggestion = nil
        terminalView.inlineSuggestionOverlay.hide()
        candidatePanel.dismiss()
    }

    public func markNotificationsRead() {
        guard hasUnreadNotification else { return }
        hasUnreadNotification = false
        onChange?(self)
    }

    /// On-demand process tree snapshot for the right Details Panel `Info` tab (zero polling).
    public func currentProcessTree() -> [ProcessDescriptor] {
        guard !hasExited, !isTerminating else { return [] }
        guard let fg = terminalView.foregroundPid ?? trackedAgentPID else { return [] }

        var result: [ProcessDescriptor] = []
        var visited = Set<pid_t>()

        func appendIfPresent(_ pid: pid_t) {
            guard pid > 1, visited.insert(pid).inserted else { return }
            if let desc = ProcessInspector.inspect(pid: pid) {
                result.append(desc)
            }
        }

        if let tracked = trackedAgentPID {
            appendIfPresent(tracked)
            for child in ProcessInspector.childPIDs(of: tracked).prefix(8) {
                appendIfPresent(child)
            }
        }
        appendIfPresent(fg)
        for child in ProcessInspector.childPIDs(of: fg).prefix(8) {
            appendIfPresent(child)
        }
        return result
    }

    // MARK: - Prompt Quick Jump (Right Sidebar -> Terminal Viewport)

    @discardableResult
    public func jumpToPrompt(id promptID: String) -> Bool {
        guard !hasExited, !isTerminating else { return false }
        guard let entry = promptHistory.first(where: { $0.id == promptID }) else { return false }

        clearSearchHighlightTask?.cancel()
        clearSearchHighlightTask = nil
        pendingSearchJumpNeedle = nil

        terminalView.focusTerminal()

        // Prefer the exact recorded scrollback row when captured live (handles repeated
        // short prompts like "继续" or "ok" accurately without jumping to an earlier match).
        if let anchorRow = entry.anchorRow {
            let targetRow: UInt = anchorRow > 2 ? anchorRow - 2 : 0
            return terminalView.scrollToRow(targetRow)
        }

        // For historical prompts loaded from JSONL transcripts (e.g. `--resume`), leverage
        // Ghostty's native scrollback search + highlight + navigate_search.
        let needle = entry.searchNeedle
        guard !needle.isEmpty else { return false }
        pendingSearchJumpNeedle = needle
        return terminalView.performBindingAction("search:\(needle)")
    }

    // MARK: - Hook Event Fusion (Highest Priority Signal)

    public func applyHookEvent(_ event: HookEvent) {
        guard !hasExited, !isTerminating else { return }

        var changed = false

        if let incomingAgent = event.agent, incomingAgent != .shell, agentKind != incomingAgent {
            agentKind = incomingAgent
            changed = true
        }

        if let cwd = event.cwd, Self.isUsableDirectory(cwd) {
            if updateWorkingDirectory(cwd) {
                changed = true
            }
        }

        if let sid = event.sessionID, sessionID != sid {
            sessionID = sid
            changed = true
        }
        if let path = event.transcriptPath, transcriptPath != path {
            transcriptPath = path
            startTranscriptWatcherIfNeeded(path: path, agentKind: agentKind)
            changed = true
        }

        // Capture real user prompt delivered by Claude `UserPromptSubmit` or custom hook.
        if let prompt = event.prompt, !prompt.isEmpty {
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

        if let msg = event.notificationMessage ?? event.notificationTitle, !msg.isEmpty {
            if latestNotification != msg {
                latestNotification = msg
                changed = true
            }
        }

        switch event.event {
        case .running:
            hasActiveHookSignal = true
            if status != .running {
                status = .running
                changed = true
            }
        case .waitingInput:
            hasActiveHookSignal = true
            let wasWaiting = (status == .waitingInput)
            if status != .waitingInput {
                status = .waitingInput
                changed = true
            }
            if latestNotification == nil {
                latestNotification = "Waiting for input"
            }
            if !hasUnreadNotification {
                hasUnreadNotification = true
                changed = true
            }
            if !wasWaiting, WispSettings.shared.values.notifyWhenWaitingInput, !NSApp.isActive {
                NSSound.beep()
                NSApp.requestUserAttention(.informationalRequest)
            }
        case .idle:
            hasActiveHookSignal = true
            if status != .idle {
                status = .idle
                changed = true
            }
        case .sessionEnd:
            hasActiveHookSignal = false
            transcriptWatcher.stop()
            sessionID = nil
            transcriptPath = nil
            if status != .idle {
                status = .idle
                changed = true
            }
            if markAllSubagentsIdle() {
                changed = true
            }
        case .subagentStart:
            hasActiveHookSignal = true
            if let subPayload = event.subagent, upsertSubagent(from: subPayload, defaultStatus: .running) {
                changed = true
            }
            if status == .idle {
                status = .running
                changed = true
            }
        case .subagentStop:
            hasActiveHookSignal = true
            if let subPayload = event.subagent {
                let targetStatus = subPayload.state?.agentStatus ?? .idle
                if upsertSubagent(from: subPayload, defaultStatus: targetStatus) {
                    changed = true
                }
            }
        }

        // Ensure kqueue NOTE_EXIT is attached to the active agent process even if a Hook
        // was the very first signal observed for this run.
        if trackedAgentPID == nil, event.event != .sessionEnd {
            scheduleForegroundInspection(delayMs: 50, followUpDelayMs: nil)
        }

        if changed {
            onChange?(self)
        }
    }

    // MARK: - Event-Driven Foreground Process Inspection (Zero Polling)

    /// Schedules a single debounced `libproc` inspection (plus an optional single follow-up
    /// if no agent process has appeared yet). Never creates a repeating timer.
    public func scheduleForegroundInspection(delayMs: UInt64 = 150, followUpDelayMs: UInt64? = nil) {
        guard !hasExited, !isTerminating else { return }

        pendingInspectTask?.cancel()
        followUpInspectTask?.cancel()
        followUpInspectTask = nil

        pendingInspectTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.inspectForegroundNow()

            if let followUpDelayMs, self.trackedAgentPID == nil, !self.hasExited, !self.isTerminating {
                self.followUpInspectTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: followUpDelayMs * 1_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.inspectForegroundNow()
                }
            }
        }
    }

    /// Runs a single synchronous `libproc` + `KERN_PROCARGS2` check (< 0.1ms) and fuses
    /// any newly discovered agent/CWD into tab state without clobbering active Hook signals.
    public func inspectForegroundNow() {
        guard !hasExited, !isTerminating else { return }
        guard let fg = terminalView.foregroundPid else { return }
        guard let inspection = ProcessInspector.inspectForeground(pgidOrPID: fg) else { return }

        var changed = false

        if let cwd = inspection.workingDirectory, Self.isUsableDirectory(cwd) {
            if updateWorkingDirectory(cwd) {
                changed = true
            }
        }

        if let detectedAgent = inspection.detectedAgent {
            let newPID = inspection.agentPID
            let previousPID = trackedAgentPID
            let replacedPreviousAgent = previousPID != nil && newPID != nil && previousPID != newPID

            if agentKind != detectedAgent {
                agentKind = detectedAgent
                changed = true
            }

            if replacedPreviousAgent {
                hasActiveHookSignal = false
                transcriptWatcher.stop()
            }

            if let newPID {
                trackedAgentPID = newPID
                exitWatcher.watch(pid: newPID) { [weak self] exitedPID in
                    self?.handleWatchedAgentExit(pid: exitedPID)
                }
            }

            // If no transcript has been provided by Hooks yet, attempt a 1-shot discovery
            // for Claude/Pi so historical prompts populate even without hooks installed.
            if WispSettings.shared.values.autoDiscoverTranscriptPrompts,
               transcriptWatcher.watchedPath == nil
            {
                if let knownPath = transcriptPath {
                    startTranscriptWatcherIfNeeded(path: knownPath, agentKind: detectedAgent)
                } else if let discovered = PromptTranscriptReader.discoverLatestTranscript(
                    agentKind: detectedAgent,
                    workingDirectory: workingDirectory
                ) {
                    transcriptPath = discovered.path
                    startTranscriptWatcherIfNeeded(path: discovered.path, agentKind: detectedAgent)
                }
            }

            // Fallback signal: when no Hook has taken ownership for this agent run, mark running.
            if !hasActiveHookSignal, status != .running {
                status = .running
                changed = true
            }
        } else if let watchedPID = trackedAgentPID, !ProcessInspector.isProcessAlive(pid: watchedPID) {
            handleWatchedAgentExit(pid: watchedPID)
            return
        } else if trackedAgentPID == nil && launchAgentKind == .shell && !hasActiveHookSignal {
            if agentKind != .shell {
                agentKind = .shell
                changed = true
            }
            if status != .idle {
                status = .idle
                changed = true
            }
        }

        if changed {
            onChange?(self)
        }
    }

    private func handleWatchedAgentExit(pid: pid_t) {
        guard !hasExited, !isTerminating else { return }
        guard trackedAgentPID == nil || trackedAgentPID == pid else { return }

        exitWatcher.stop()
        transcriptWatcher.stop()
        trackedAgentPID = nil
        hasActiveHookSignal = false
        sessionID = nil
        transcriptPath = nil

        var changed = false
        let fallbackKind: AgentKind = launchAgentKind == .shell ? .shell : launchAgentKind
        if agentKind != fallbackKind {
            agentKind = fallbackKind
            changed = true
        }
        if status != .idle {
            status = .idle
            changed = true
        }
        if markAllSubagentsIdle() {
            changed = true
        }

        if changed {
            onChange?(self)
        }

        // Refresh shell CWD once after the foreground agent exits.
        scheduleForegroundInspection(delayMs: 80, followUpDelayMs: nil)
    }

    private func startTranscriptWatcherIfNeeded(path: String, agentKind: AgentKind) {
        guard !hasExited, !isTerminating, !path.isEmpty else { return }
        transcriptWatcher.watch(path: path, agentKind: agentKind) { [weak self] entries in
            guard let self, !self.hasExited, !self.isTerminating else { return }
            if self.mergePromptEntries(entries) {
                self.onChange?(self)
            }
        }
    }

    private func activeViewportStartRow() -> Int {
        guard let sb = lastScrollbar, sb.total > sb.len else { return 0 }
        return Int(sb.total - sb.len)
    }

    private var isScrolledIntoHistory: Bool {
        guard let sb = lastScrollbar, sb.total > sb.len else { return false }
        return sb.offset + sb.len < sb.total
    }

    private func capturePromptFromVisibleScreen() {
        guard !hasExited, !isTerminating, let surface = attachedSurface else { return }
        guard let screenTail = surface.readScreenText(fromRow: activeViewportStartRow()),
              let promptText = Self.extractInputPrompt(fromScreenTail: screenTail, agentKind: agentKind)
        else {
            return
        }

        // On-device learning for shell commands (respecting On-device Learning & Skip Secrets).
        if agentKind == .shell && isForegroundInteractiveShell() {
            CompletionDatabase.shared.recordCommand(promptText)
        }

        let entry = PromptHistoryEntry(
            text: promptText,
            timestamp: Date(),
            source: .terminalInput,
            anchorRow: currentPromptAnchorRow(),
            agentKind: agentKind
        )
        if mergePromptEntries([entry]) {
            onChange?(self)
        }
    }

    // MARK: - Shell Autocomplete (Inline Suggestion, Candidate Panel, Tab Path Resolution)

    private func isForegroundInteractiveShell() -> Bool {
        guard agentKind == .shell, trackedAgentPID == nil else { return false }
        guard let fg = terminalView.foregroundPid, fg > 1 else { return true }
        if fg == verifiedShellPID {
            return true
        }
        let procName = (ProcessInspector.inspect(pid: fg)?.processName ?? "").lowercased()
        let shells: Set<String> = ["zsh", "-zsh", "bash", "-bash", "fish", "-fish", "sh", "-sh", "nu"]
        let isShell = procName.isEmpty || shells.contains(procName)
        if isShell {
            verifiedShellPID = fg
        }
        return isShell
    }

    private func readCurrentShellInputLine(cursorColumn: Int? = nil) -> String? {
        guard let surface = attachedSurface, !isScrolledIntoHistory else { return nil }
        guard let tail = surface.readScreenText(fromRow: activeViewportStartRow()) else { return nil }
        return ShellAutocompleteEngine.extractShellInputLine(
            fromScreenText: tail,
            cursorColumn: cursorColumn
        )
    }

    private func handleAutocompleteKeyIntercept(_ event: NSEvent) -> Bool {
        guard !hasExited, !isTerminating, isForegroundInteractiveShell() else {
            clearAutocompleteUI()
            return false
        }
        // Do not interfere while an IME (Chinese/Japanese) composition is open.
        if terminalView.hasMarkedText() {
            clearAutocompleteUI()
            return false
        }

        let settings = WispSettings.shared.values
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isUnmodified = modifiers.isDisjoint(with: [.command, .control, .option, .shift])
        let keyCode = event.keyCode

        // 1. Candidate panel navigation & acceptance when visible
        if candidatePanel.isVisible {
            if isUnmodified {
                switch keyCode {
                case 125: // Down Arrow
                    candidatePanel.moveSelection(by: 1)
                    return true
                case 126: // Up Arrow
                    candidatePanel.moveSelection(by: -1)
                    return true
                case 53: // Escape
                    candidatePanel.dismiss()
                    return true
                case 36, 76: // Return / Enter
                    if let selected = candidatePanel.selectedCandidate {
                        acceptAutocompleteCandidate(selected)
                        return true
                    }
                default:
                    if matchesAcceptKey(keyCode: keyCode, setting: settings.acceptSuggestionKey),
                       let selected = candidatePanel.selectedCandidate
                    {
                        acceptAutocompleteCandidate(selected)
                        return true
                    }
                }
            }
            return false
        }

        // 2. Option + Right Arrow (`⌥→`): accept next word chunk of faded inline ghost suggestion
        if modifiers == .option, keyCode == 124,
           let inline = currentInlineSuggestion,
           let suffix = inline.inlineGhostSuffix,
           !suffix.isEmpty
        {
            let chunk = ShellAutocompleteEngine.nextWordChunk(of: suffix)
            if !chunk.isEmpty {
                clearAutocompleteUI()
                _ = terminalView.paste(text: chunk)
                scheduleAutocompleteRefresh(initialDelayMs: 30, retryIfUnchanged: true)
                return true
            }
        }

        guard isUnmodified else {
            if modifiers.contains(.control) && (event.charactersIgnoringModifiers == "c"
                || event.charactersIgnoringModifiers == "u"
                || event.charactersIgnoringModifiers == "d"
                || event.charactersIgnoringModifiers == "w"
                || event.charactersIgnoringModifiers == "l")
            {
                clearAutocompleteUI()
                lastAutocompleteInputLine = nil
            }
            return false
        }

        // 3. Accept visible inline ghost suggestion (`Tab`, `Right Arrow`, or either)
        if let inline = currentInlineSuggestion,
           matchesAcceptKey(keyCode: keyCode, setting: settings.acceptSuggestionKey)
        {
            acceptAutocompleteCandidate(inline)
            return true
        }

        // 4. Otty `Tab to Resolve Paths` (pinyin / romaji / typos -> real path)
        if keyCode == 48, settings.tabToResolvePaths {
            let geometry = terminalView.cursorCellGeometry(surface: attachedSurface)
            if let inputLine = readCurrentShellInputLine(cursorColumn: geometry.cursorColumn) {
                let resolved = autocompleteEngine.resolvePathOnTab(
                    inputLine: inputLine,
                    workingDirectory: resolvedWorkingDirectory
                )
                if resolved.count == 1, let only = resolved.first {
                    acceptAutocompleteCandidate(only)
                    return true
                } else if resolved.count > 1, let window = terminalView.window {
                    terminalView.inlineSuggestionOverlay.hide()
                    currentInlineSuggestion = nil
                    candidatePanel.show(
                        candidates: resolved,
                        anchoredToScreenRect: terminalView.cursorScreenRect(),
                        parentWindow: window,
                        theme: ThemeManager.shared.activeTheme
                    )
                    return true
                }
            }
        }

        // 5. Explicit Candidate Panel trigger (`Escape Key` or `Tab`)
        let triggersPanel: Bool = switch settings.candidatePanelTrigger {
        case .escapeKey: keyCode == 53
        case .tabKey: keyCode == 48
        case .auto, .off: false
        }
        if triggersPanel,
           let window = terminalView.window
        {
            let geometry = terminalView.cursorCellGeometry(surface: attachedSurface)
            if let inputLine = readCurrentShellInputLine(cursorColumn: geometry.cursorColumn) {
                let result = autocompleteEngine.suggest(
                    for: inputLine,
                    workingDirectory: resolvedWorkingDirectory,
                    allowPhoneticPaths: settings.tabToResolvePaths
                )
                if !result.candidates.isEmpty {
                    candidatePanel.show(
                        candidates: result.candidates,
                        anchoredToScreenRect: terminalView.cursorScreenRect(),
                        parentWindow: window,
                        theme: ThemeManager.shared.activeTheme
                    )
                    return true
                }
            }
        }

        return false
    }

    private func handleAutocompletePostKey(_ event: NSEvent) {
        guard !hasExited, !isTerminating else { return }
        let settings = WispSettings.shared.values
        guard settings.inlineSuggestionEnabled || settings.candidatePanelTrigger == .auto || candidatePanel.isVisible else {
            clearAutocompleteUI()
            return
        }
        guard isForegroundInteractiveShell(), !terminalView.hasMarkedText() else {
            clearAutocompleteUI()
            return
        }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || modifiers.contains(.control) {
            clearAutocompleteUI()
            return
        }

        // Only refresh on printable characters or backspace (keyCode 51) / forward delete (117).
        let keyCode = event.keyCode
        let isDelete = keyCode == 51 || keyCode == 117
        let hasPrintable = (event.characters?.unicodeScalars.contains { $0.value >= 0x20 && $0.value != 0x7F } ?? false)
        guard isDelete || hasPrintable else {
            if keyCode == 123 || keyCode == 124 || keyCode == 125 || keyCode == 126 || keyCode == 53 {
                clearAutocompleteUI()
            }
            return
        }

        // Immediately hide the previous ghost text so it never overlaps the newly typed character
        // during the ~20ms PTY echo round-trip.
        terminalView.inlineSuggestionOverlay.hide()
        currentInlineSuggestion = nil
        scheduleAutocompleteRefresh(initialDelayMs: 20, retryIfUnchanged: true)
    }

    private func scheduleAutocompleteRefresh(initialDelayMs: UInt64, retryIfUnchanged: Bool) {
        let previousLine = lastAutocompleteInputLine
        autocompleteTask?.cancel()
        autocompleteTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
            guard !Task.isCancelled, let self, !self.hasExited, !self.isTerminating else { return }
            let changed = self.refreshAutocompleteOverlays(comparingAgainst: previousLine)
            if retryIfUnchanged && !changed {
                try? await Task.sleep(nanoseconds: 65_000_000)
                guard !Task.isCancelled, !self.hasExited, !self.isTerminating else { return }
                _ = self.refreshAutocompleteOverlays(comparingAgainst: previousLine)
            }
        }
    }

    @discardableResult
    private func refreshAutocompleteOverlays(comparingAgainst previousLine: String? = nil) -> Bool {
        let settings = WispSettings.shared.values
        guard isForegroundInteractiveShell(),
              !terminalView.hasMarkedText(),
              !isScrolledIntoHistory
        else {
            lastAutocompleteInputLine = nil
            clearAutocompleteUI()
            return previousLine != nil
        }

        let geometry = terminalView.cursorCellGeometry(surface: attachedSurface)
        guard let inputLine = readCurrentShellInputLine(cursorColumn: geometry.cursorColumn),
              !inputLine.trimmingCharacters(in: .whitespaces).isEmpty
        else {
            lastAutocompleteInputLine = nil
            clearAutocompleteUI()
            return previousLine != nil
        }

        let didChange = (inputLine != previousLine)
        lastAutocompleteInputLine = inputLine

        let result = autocompleteEngine.suggest(
            for: inputLine,
            workingDirectory: resolvedWorkingDirectory,
            allowPhoneticPaths: settings.tabToResolvePaths
        )

        let theme = ThemeManager.shared.activeTheme
        if settings.inlineSuggestionEnabled,
           let inline = result.inlineSuggestion,
           let suffix = inline.inlineGhostSuffix,
           !suffix.isEmpty
        {
            currentInlineSuggestion = inline
            let overlayBounds = terminalView.inlineSuggestionOverlay.superview?.bounds ?? terminalView.bounds
            terminalView.inlineSuggestionOverlay.show(
                suffix: suffix,
                geometry: geometry,
                in: overlayBounds,
                theme: theme,
                settings: settings
            )
        } else {
            currentInlineSuggestion = nil
            terminalView.inlineSuggestionOverlay.hide()
        }

        if (candidatePanel.isVisible || settings.candidatePanelTrigger == .auto),
           let window = terminalView.window
        {
            if result.candidates.isEmpty {
                candidatePanel.dismiss()
            } else {
                candidatePanel.show(
                    candidates: result.candidates,
                    anchoredToScreenRect: terminalView.cursorScreenRect(),
                    parentWindow: window,
                    theme: theme
                )
            }
        }
        return didChange
    }

    private func acceptAutocompleteCandidate(_ candidate: AutocompleteCandidate) {
        clearAutocompleteUI()
        for _ in 0 ..< candidate.replaceBackspaces {
            _ = terminalView.sendKey(TerminalKeyPress(.backspace))
        }
        if !candidate.insertText.isEmpty {
            _ = terminalView.paste(text: candidate.insertText)
            // If the accepted completion ends with `/` or space (e.g. directory or subcommand prefix),
            // chain a quick follow-up ghost suggestion automatically!
            if candidate.insertText.hasSuffix("/") || candidate.insertText.hasSuffix(" ") {
                scheduleAutocompleteRefresh(initialDelayMs: 40, retryIfUnchanged: true)
            }
        }
    }

    private func matchesAcceptKey(keyCode: UInt16, setting: AcceptSuggestionKey) -> Bool {
        switch setting {
        case .tab: keyCode == 48
        case .rightArrow: keyCode == 124
        case .tabOrRightArrow: keyCode == 48 || keyCode == 124
        }
    }

    private func currentPromptAnchorRow() -> UInt? {
        guard let sb = lastScrollbar, sb.total > 0 else { return nil }
        if sb.total <= sb.len {
            return 0
        }
        let lead = min(sb.len, 10)
        return UInt(sb.total > lead ? sb.total - lead : 0)
    }

    /// Merges incoming prompt entries while deduplicating live screen captures against
    /// Hook / JSONL entries and preserving live `anchorRow` scrollback coordinates.
    @discardableResult
    public func mergePromptEntries(_ incoming: [PromptHistoryEntry]) -> Bool {
        guard !incoming.isEmpty else { return false }
        var changed = false

        for entry in incoming {
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // 1. Exact ID match: upgrade metadata if richer while keeping existing anchorRow.
            if let idx = promptHistory.firstIndex(where: { $0.id == entry.id }) {
                var existing = promptHistory[idx]
                if existing.anchorRow == nil, let anchor = entry.anchorRow {
                    existing.anchorRow = anchor
                    promptHistory[idx] = existing
                    changed = true
                }
                if entry.text.count > existing.text.count {
                    existing.text = entry.text
                    existing.preview = entry.preview
                    existing.source = entry.source
                    promptHistory[idx] = existing
                    changed = true
                }
                continue
            }

            // 2. Deduplicate a live `.terminalInput` capture with a `.hook` or `.transcript`
            //    event that describes the exact same submitted prompt within a short window.
            let recentRangeStart = max(0, promptHistory.count - 4)
            if let matchIdx = promptHistory[recentRangeStart...].firstIndex(where: { existing in
                let samePreview = existing.preview == entry.preview
                    || (existing.source == .terminalInput && entry.preview.hasPrefix(existing.preview))
                    || (entry.source == .terminalInput && existing.preview.hasPrefix(entry.preview))
                guard samePreview else { return false }
                let delta = abs(existing.timestamp.timeIntervalSince(entry.timestamp))
                return delta < 20.0 || (existing.source == .transcript && entry.source == .transcript)
            }) {
                var existing = promptHistory[matchIdx]
                let mergedAnchor = existing.anchorRow ?? entry.anchorRow
                // Upgrade terminalInput -> hook/transcript when fuller text arrives.
                if existing.source == .terminalInput && entry.source != .terminalInput {
                    let upgraded = PromptHistoryEntry(
                        id: entry.id,
                        text: entry.text,
                        preview: entry.preview,
                        timestamp: entry.timestamp,
                        source: entry.source,
                        anchorRow: mergedAnchor,
                        agentKind: entry.agentKind != .shell ? entry.agentKind : existing.agentKind
                    )
                    if promptHistory[matchIdx] != upgraded {
                        promptHistory[matchIdx] = upgraded
                        changed = true
                    }
                } else if existing.anchorRow == nil, let anchor = entry.anchorRow {
                    existing.anchorRow = anchor
                    promptHistory[matchIdx] = existing
                    changed = true
                }
                continue
            }

            promptHistory.append(entry)
            changed = true
        }

        if promptHistory.count > Self.maxPromptHistoryCount {
            promptHistory.removeFirst(promptHistory.count - Self.maxPromptHistoryCount)
        }
        return changed
    }

    /// Extracts the active user input line from the tail of the visible screen immediately
    /// before Enter is dispatched (works for Claude `❯`, Codex `›`, Pi `>`, and shell prompts).
    public static func extractInputPrompt(fromScreenTail screenTail: String, agentKind: AgentKind) -> String? {
        let lines = screenTail
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return nil }

        // Scan upwards through the bottom lines (skipping bottom status bars / borders).
        for line in lines.reversed().prefix(8) {
            if isLikelyDecoratorOrStatusBar(line) {
                continue
            }
            if let extracted = stripPromptPrefix(from: line, agentKind: agentKind) {
                let cleaned = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
                // Ignore empty inputs or trivial single-key confirmation responses.
                guard cleaned.count >= 2 else { return nil }
                return cleaned
            }
        }
        return nil
    }

    private static func isLikelyDecoratorOrStatusBar(_ line: String) -> Bool {
        let stripped = line.trimmingCharacters(in: CharacterSet(charactersIn: "─━═┄┈┌┐└┘├┤┬┴┼╭╮╰╯│┃ "))
        if stripped.isEmpty { return true }
        let lower = line.lowercased()
        if lower.contains("bypass permissions") || lower.contains("shift+tab") || lower.contains("esc to interrupt") {
            return true
        }
        return false
    }

    private static func stripPromptPrefix(from line: String, agentKind: AgentKind) -> String? {
        // Common TUI prompt glyphs (Claude `❯`, Codex `›`, Pi `>`, generic `»`).
        let directPrefixes = ["❯ ", "› ", "> ", "» ", "$ ", "% "]
        for prefix in directPrefixes where line.hasPrefix(prefix) {
            return String(line.dropFirst(prefix.count))
        }

        // Shell prompts often have user/path/branch before `❯ `, `$ `, `% `, or `➜ `.
        if agentKind == .shell {
            let markers = [" ❯ ", " ➜ ", " $ ", " % "]
            for marker in markers {
                if let range = line.range(of: marker, options: .backwards) {
                    return String(line[range.upperBound...])
                }
            }
        }
        return nil
    }

    private func cancelPendingInspections() {
        pendingInspectTask?.cancel()
        pendingInspectTask = nil
        followUpInspectTask?.cancel()
        followUpInspectTask = nil
    }

    @discardableResult
    private func updateWorkingDirectory(_ path: String) -> Bool {
        let nextProject = AgentClassifier.projectName(for: path)
        let nextBranch = GitInfoReader.read(for: path)?.branch
        let dirChanged = workingDirectory != path
        let projectChanged = projectName != nextProject
        let branchChanged = gitBranch != nextBranch
        workingDirectory = path
        projectName = nextProject
        gitBranch = nextBranch
        return dirChanged || projectChanged || branchChanged
    }

    @discardableResult
    private func upsertSubagent(from payload: HookSubagentPayload, defaultStatus: AgentStatus) -> Bool {
        let now = Date()
        let nextStatus = payload.state?.agentStatus ?? defaultStatus

        if let index = subagents.firstIndex(where: { $0.id == payload.id }) {
            var existing = subagents[index]
            if let name = payload.name, !name.isEmpty { existing.name = name }
            if let task = payload.task, !task.isEmpty { existing.task = task }
            if let path = payload.transcriptPath, !path.isEmpty { existing.transcriptPath = path }
            existing.status = nextStatus
            existing.updatedAt = now
            if subagents[index] != existing {
                subagents[index] = existing
                return true
            }
            return false
        }

        let node = SubagentNode(
            id: payload.id,
            name: payload.name ?? payload.id,
            task: payload.task,
            status: nextStatus,
            transcriptPath: payload.transcriptPath,
            startedAt: now,
            updatedAt: now
        )
        subagents.append(node)
        return true
    }

    @discardableResult
    private func markAllSubagentsIdle() -> Bool {
        var changed = false
        for index in subagents.indices where subagents[index].status != .idle {
            subagents[index].status = .idle
            subagents[index].updatedAt = Date()
            changed = true
        }
        return changed
    }

    // MARK: - Helpers

    public static func surfaceEnvironment(tabID: UUID, socketPath: String?) -> [String: String] {
        let settings = WispSettings.shared.values
        let term = settings.termValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var env: [String: String] = [
            "WISP_TAB_ID": tabID.uuidString,
            "TERM": term.isEmpty ? "xterm-256color" : term,
            "COLORTERM": "truecolor",
            "TERM_PROGRAM": "Wisp",
        ]
        if let socketPath, !socketPath.isEmpty {
            env["WISP_SOCKET"] = socketPath
        }
        if let hookBin = bundledHookBinaryPath() {
            env["WISP_HOOK_BIN"] = hookBin
        }
        let claudeDir = settings.claudeConfigDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !claudeDir.isEmpty {
            env["CLAUDE_CONFIG_DIR"] = (claudeDir as NSString).expandingTildeInPath
        }
        let codexDir = settings.codexHomeDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !codexDir.isEmpty {
            env["CODEX_HOME"] = (codexDir as NSString).expandingTildeInPath
        }
        if ProcessInfo.processInfo.environment["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        return env
    }

    /// Resolves `wisp-hook` inside `Wisp.app/Contents/Helpers/wisp-hook` (or adjacent
    /// to the executable in SwiftPM dev builds) if present.
    public static func bundledHookBinaryPath() -> String? {
        let fm = FileManager.default
        let bundleHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/wisp-hook")
            .path
        if fm.isExecutableFile(atPath: bundleHelper) {
            return bundleHelper
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let sibling = execDir.appendingPathComponent("wisp-hook").path
            if fm.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        return nil
    }

    /// Returns `nil` for default login shells so Ghostty `.exec` runs the user's shell
    /// with built-in shell integration (`OSC 7` / `OSC 133` / `OSC 2`).
    /// For direct Agent launches, wraps in an interactive login shell so user PATH
    /// entries like `~/.local/bin` are available when launched from a GUI `.app`.
    public static func resolvedLaunchCommand(for profile: TabLaunchProfile) -> String? {
        let customShell = WispSettings.shared.values.customShellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawCommand = profile.command?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommand.isEmpty
        else {
            if !customShell.isEmpty, FileManager.default.isExecutableFile(atPath: customShell) {
                return "\(shellQuote(customShell)) -l"
            }
            return nil
        }
        let shell = (!customShell.isEmpty && FileManager.default.isExecutableFile(atPath: customShell))
            ? customShell
            : loginShellPath()
        let inner = "exec \(rawCommand)"
        return "\(shellQuote(shell)) -lic \(shellQuote(inner))"
    }

    public static func loginShellPath() -> String {
        if let pw = getpwuid(getuid()), let cShell = pw.pointee.pw_shell {
            let path = String(cString: cShell)
            if !path.isEmpty { return path }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func resolveInitialDirectory(_ candidate: String?) -> String {
        if let candidate, isUsableDirectory(candidate) {
            return candidate
        }
        return NSHomeDirectory()
    }

    private static func isUsableDirectory(_ path: String) -> Bool {
        guard !path.isEmpty, path.hasPrefix("/") else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

// MARK: - libghostty Surface Delegates

extension TerminalSession: TerminalSurfaceLifecycleDelegate {
    public func terminalDidAttachSurface(_ surface: TerminalSurface) {
        attachedSurface = surface
        // One-shot discovery shortly after PTY startup so directly launched agents attach
        // kqueue NOTE_EXIT and initial shell CWD is synced.
        scheduleForegroundInspection(delayMs: 200, followUpDelayMs: 800)
    }

    public func terminalDidDetachSurface() {
        attachedSurface = nil
        cancelPendingInspections()
        exitWatcher.stop()
        transcriptWatcher.stop()
    }
}

extension TerminalSession: TerminalSurfaceScrollbarDelegate {
    public func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        lastScrollbar = scrollbar
        if isScrolledIntoHistory {
            clearAutocompleteUI()
        }
    }
}

extension TerminalSession: TerminalSurfaceSearchDelegate {
    public func terminalDidStartSearch(needle _: String?) {}

    public func terminalDidUpdateSearchTotal(_ total: Int?) {
        guard pendingSearchJumpNeedle != nil else { return }
        guard let total else { return }
        pendingSearchJumpNeedle = nil

        if total > 0 {
            _ = terminalView.performBindingAction("navigate_search:next")
            let delayNs = UInt64(max(0.5, WispSettings.shared.values.promptJumpHighlightSeconds) * 1_000_000_000)
            clearSearchHighlightTask?.cancel()
            clearSearchHighlightTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self, !self.hasExited else { return }
                _ = self.terminalView.performBindingAction("end_search")
            }
        } else {
            _ = terminalView.performBindingAction("end_search")
        }
    }

    public func terminalDidUpdateSearchSelected(_: Int?) {}

    public func terminalDidEndSearch() {
        pendingSearchJumpNeedle = nil
    }
}

extension TerminalSession: TerminalSurfaceTitleDelegate {
    public func terminalDidChangeTitle(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, oscTitle != trimmed else { return }
        oscTitle = trimmed
        if WispSettings.shared.values.allowProgramsToSetTitle {
            onChange?(self)
        }

        // Only trigger a debounced 1-shot inspection when we are not already tracking an
        // agent PID via kqueue NOTE_EXIT (prevents spinner title frames from waking libproc).
        if trackedAgentPID == nil {
            scheduleForegroundInspection(delayMs: 120, followUpDelayMs: nil)
        }
    }
}

extension TerminalSession: TerminalSurfacePwdDelegate {
    public func terminalDidChangeWorkingDirectory(_ path: String) {
        guard Self.isUsableDirectory(path) else { return }
        reportedWorkingDirectory = path
        if updateWorkingDirectory(path) {
            onChange?(self)
        }
        if trackedAgentPID == nil {
            scheduleForegroundInspection(delayMs: 100, followUpDelayMs: nil)
        }
    }
}

extension TerminalSession: TerminalSurfaceCommandFinishedDelegate {
    public func terminalDidFinishCommand(exitCode _: Int?, durationNanos _: UInt64) {
        verifiedShellPID = 0
        lastAutocompleteInputLine = nil
        clearAutocompleteUI()
        // Shell prompt returned after a command finished: inspect once to ensure any exited
        // agent cleanly returns to `.idle` even if a Hook event was dropped.
        scheduleForegroundInspection(delayMs: 40, followUpDelayMs: nil)
    }
}

extension TerminalSession: TerminalSurfaceCloseDelegate {
    public func terminalDidClose(processAlive _: Bool) {
        guard !isTerminating else { return }
        isTerminating = true
        hasExited = true
        cancelPendingInspections()
        exitWatcher.stop()
        transcriptWatcher.stop()
        attachedSurface = nil
        onExited?(self)
    }
}

extension TerminalSession: TerminalSurfaceBellDelegate {
    public func terminalDidRingBell() {
        NSSound.beep()
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }
}

extension TerminalSession: TerminalSurfaceDesktopNotificationDelegate {
    public func terminalDidRequestDesktopNotification(title: String, body: String) {
        let summary = [title, body]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
        guard !summary.isEmpty else { return }
        latestNotification = summary
        hasUnreadNotification = true
        onChange?(self)
    }
}

extension TerminalSession: TerminalSurfaceOpenURLDelegate {
    public func terminalDidRequestOpenURL(_ url: String, kind _: TerminalOpenURLKind) {
        guard let target = URL(string: url),
              let scheme = target.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "mailto"
        else { return }
        NSWorkspace.shared.open(target)
    }
}

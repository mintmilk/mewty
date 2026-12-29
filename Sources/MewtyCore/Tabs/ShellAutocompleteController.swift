import AppKit
import Darwin
import Foundation
import GhosttyTerminal

/// Owns shell autocomplete state, `ShellAutocompleteEngine`, floating `AutocompleteCandidatePanel`,
/// keycode interception, lightweight interactive-shell detection, and off-MainActor suggestion refresh.
@MainActor
public final class ShellAutocompleteController {
    /// Snapshot of live session state passed into the autocomplete controller.
    public struct SessionContext {
        public let isAlive: Bool
        public let agentKind: AgentKind
        public let trackedAgentPID: pid_t?
        public let foregroundPID: pid_t?
        public let workingDirectory: String
        public let surface: TerminalSurface?
        public let activeViewportStartRow: Int
        public let isScrolledIntoHistory: Bool

        public init(
            isAlive: Bool,
            agentKind: AgentKind,
            trackedAgentPID: pid_t?,
            foregroundPID: pid_t?,
            workingDirectory: String,
            surface: TerminalSurface?,
            activeViewportStartRow: Int,
            isScrolledIntoHistory: Bool
        ) {
            self.isAlive = isAlive
            self.agentKind = agentKind
            self.trackedAgentPID = trackedAgentPID
            self.foregroundPID = foregroundPID
            self.workingDirectory = workingDirectory
            self.surface = surface
            self.activeViewportStartRow = activeViewportStartRow
            self.isScrolledIntoHistory = isScrolledIntoHistory
        }
    }

    private let engine: ShellAutocompleteEngine
    private let candidatePanel = AutocompleteCandidatePanel()
    private let settings: MewtySettings
    private let themeManager: ThemeManager
    private weak var terminalView: MewtyTerminalView?
    private var contextProvider: (() -> SessionContext?)?

    private nonisolated(unsafe) var autocompleteTask: Task<Void, Never>?
    private var refreshGeneration: UInt64 = 0
    private var currentInlineSuggestion: AutocompleteCandidate?
    private var lastAutocompleteInputLine: String?
    private var lastAutocompleteResult: AutocompleteResult?
    private var lastResolvedWorkingDirectory: String?
    private var verifiedShellPID: pid_t = 0

    public init(
        terminalView: MewtyTerminalView,
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared,
        completionDatabase: CompletionDatabase = .shared,
        contextProvider: @escaping () -> SessionContext?
    ) {
        self.terminalView = terminalView
        self.settings = settings
        self.themeManager = themeManager
        self.engine = ShellAutocompleteEngine(database: completionDatabase)
        self.contextProvider = contextProvider

        candidatePanel.onSelectCandidate = { [weak self] candidate in
            self?.acceptCandidate(candidate)
        }
    }

    deinit {
        autocompleteTask?.cancel()
    }

    /// Lightweight interactive-shell check using a single `PROC_PIDTBSDINFO` kernel call
    /// (instead of full 4-syscall `ProcessInspector.inspect`). Returns `false` whenever no
    /// valid foreground PID (`> 1`) is reported or when a coding agent is active.
    public func isForegroundInteractiveShell(
        agentKind: AgentKind,
        trackedAgentPID: pid_t?,
        foregroundPID: pid_t?
    ) -> Bool {
        guard agentKind == .shell, trackedAgentPID == nil else { return false }
        guard let fg = foregroundPID, fg > 1 else { return false }
        if fg == verifiedShellPID {
            return true
        }
        guard let procName = ProcessInspector.basicInfo(pid: fg)?.name,
              !procName.isEmpty
        else {
            return false
        }
        let isShell = AgentClassifier.isKnownShell(procName)
        if isShell {
            verifiedShellPID = fg
        }
        return isShell
    }

    public func isForegroundInteractiveShell() -> Bool {
        guard let ctx = contextProvider?() else { return false }
        return isForegroundInteractiveShell(
            agentKind: ctx.agentKind,
            trackedAgentPID: ctx.trackedAgentPID,
            foregroundPID: ctx.foregroundPID
        )
    }

    public func resetShellVerification() {
        verifiedShellPID = 0
        lastAutocompleteInputLine = nil
        lastAutocompleteResult = nil
        lastResolvedWorkingDirectory = nil
    }

    public func clearUI() {
        refreshGeneration &+= 1
        autocompleteTask?.cancel()
        autocompleteTask = nil
        currentInlineSuggestion = nil
        lastAutocompleteResult = nil
        terminalView?.inlineSuggestionOverlay.hide()
        candidatePanel.dismiss()
    }

    public func teardown() {
        clearUI()
        candidatePanel.onSelectCandidate = nil
        contextProvider = nil
        resetShellVerification()
    }

    // MARK: - Key Interception & Post-Key Scheduling

    public func handleKeyIntercept(_ event: NSEvent) -> Bool {
        guard let terminalView,
              let ctx = contextProvider?(),
              ctx.isAlive,
              isForegroundInteractiveShell(
                  agentKind: ctx.agentKind,
                  trackedAgentPID: ctx.trackedAgentPID,
                  foregroundPID: ctx.foregroundPID
              )
        else {
            clearUI()
            return false
        }

        // Do not interfere while an IME (Chinese/Japanese) composition is open.
        if terminalView.hasMarkedText() {
            clearUI()
            return false
        }

        let settingsValues = settings.values
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isUnmodified = modifiers.isDisjoint(with: [.command, .control, .option, .shift])
        let keyCode = event.keyCode

        // 1. Candidate panel navigation & acceptance when visible
        if candidatePanel.isVisible {
            if isUnmodified {
                switch keyCode {
                case KeyCode.downArrow:
                    candidatePanel.moveSelection(by: 1)
                    return true
                case KeyCode.upArrow:
                    candidatePanel.moveSelection(by: -1)
                    return true
                case KeyCode.escape:
                    candidatePanel.dismiss()
                    return true
                case let code where KeyCode.isReturn(code):
                    if let selected = candidatePanel.selectedCandidate {
                        acceptCandidate(selected)
                        return true
                    }
                default:
                    if matchesAcceptKey(keyCode: keyCode, setting: settingsValues.acceptSuggestionKey),
                       let selected = candidatePanel.selectedCandidate
                    {
                        acceptCandidate(selected)
                        return true
                    }
                }
            }
            return false
        }

        // 2. Option + Right Arrow (`⌥→`): accept next word chunk of faded inline ghost suggestion
        if modifiers == .option, keyCode == KeyCode.rightArrow,
           let inline = currentInlineSuggestion,
           let suffix = inline.inlineGhostSuffix,
           !suffix.isEmpty
        {
            let chunk = ShellAutocompleteEngine.nextWordChunk(of: suffix)
            if !chunk.isEmpty {
                clearUI()
                _ = terminalView.paste(text: chunk)
                scheduleRefresh(initialDelayMs: 30, retryIfUnchanged: true)
                return true
            }
        }

        guard isUnmodified else {
            if modifiers.contains(.control),
               let ch = event.charactersIgnoringModifiers?.lowercased(),
               ch == "c" || ch == "u" || ch == "d" || ch == "w" || ch == "l"
            {
                clearUI()
                lastAutocompleteInputLine = nil
            }
            return false
        }

        // 3. Accept visible inline ghost suggestion (`Tab`, `Right Arrow`, or either)
        if let inline = currentInlineSuggestion,
           matchesAcceptKey(keyCode: keyCode, setting: settingsValues.acceptSuggestionKey)
        {
            acceptCandidate(inline)
            return true
        }

        // 4. `Tab to Resolve Paths` (pinyin / romaji / typos -> real path)
        // Serves warm PathResolver cache in 0 syscalls on `@MainActor`, or resolves off `@MainActor`
        // via `resolvePathOnTabAsync` (forwarding native Tab to the shell if no fuzzy match exists).
        if keyCode == KeyCode.tab, settingsValues.tabToResolvePaths {
            let coordinateView = overlayCoordinateView(for: terminalView)
            let geometry = terminalView.cursorCellGeometry(surface: ctx.surface, in: coordinateView)
            if let inputLine = readCurrentShellInputLine(in: ctx, cursorColumn: geometry.cursorColumn),
               let lastToken = ShellTokenizer.extractLastTokenForPath(from: inputLine),
               !lastToken.isEmpty
            {
                let wd = lastResolvedWorkingDirectory ?? ctx.workingDirectory
                let targetDir = PathResolver.targetDirectoryPath(for: lastToken, workingDirectory: wd)
                let hasWarmCache = targetDir.flatMap {
                    PathResolver.cachedDirectoryEntryNames(for: $0, cacheOnly: true)
                } != nil

                if hasWarmCache {
                    let resolved = engine.resolvePathOnTab(
                        inputLine: inputLine,
                        workingDirectory: wd,
                        cacheOnly: true
                    )
                    if resolved.count == 1, let only = resolved.first {
                        acceptCandidate(only)
                        return true
                    } else if resolved.count > 1, let window = terminalView.window {
                        terminalView.inlineSuggestionOverlay.hide()
                        currentInlineSuggestion = nil
                        candidatePanel.show(
                            candidates: resolved,
                            anchoredToScreenRect: terminalView.cursorScreenRect(),
                            parentWindow: window,
                            theme: themeManager.activeTheme
                        )
                        return true
                    }
                } else {
                    scheduleTabPathResolution(
                        expectedInputLine: inputLine,
                        foregroundPID: ctx.foregroundPID,
                        fallbackWD: ctx.workingDirectory,
                        alsoTriggerPanelOnMiss: settingsValues.candidatePanelTrigger == .tabKey
                    )
                    return true
                }
            }
        }

        // 5. Explicit Candidate Panel trigger (`Escape Key` or `Tab`)
        // Never performs synchronous filesystem I/O on `@MainActor`: serves cached off-MainActor
        // suggestions instantaneously, or computes them asynchronously off `@MainActor` (forwarding
        // the original key to the PTY if no candidates exist).
        let triggersPanel: Bool = switch settingsValues.candidatePanelTrigger {
        case .escapeKey: keyCode == KeyCode.escape
        case .tabKey: keyCode == KeyCode.tab
        case .auto, .off: false
        }
        if triggersPanel, let window = terminalView.window {
            let coordinateView = overlayCoordinateView(for: terminalView)
            let geometry = terminalView.cursorCellGeometry(surface: ctx.surface, in: coordinateView)
            if let inputLine = readCurrentShellInputLine(in: ctx, cursorColumn: geometry.cursorColumn) {
                if lastAutocompleteInputLine == inputLine, let cached = lastAutocompleteResult {
                    if !cached.candidates.isEmpty {
                        candidatePanel.show(
                            candidates: cached.candidates,
                            anchoredToScreenRect: terminalView.cursorScreenRect(),
                            parentWindow: window,
                            theme: themeManager.activeTheme
                        )
                        return true
                    }
                    return false
                }
                scheduleExplicitPanelRefresh(
                    expectedInputLine: inputLine,
                    foregroundPID: ctx.foregroundPID,
                    fallbackWD: ctx.workingDirectory,
                    allowPhonetic: settingsValues.tabToResolvePaths,
                    fallbackKey: keyCode == KeyCode.tab ? .tab : .escape
                )
                return true
            }
        }

        return false
    }

    public func handlePostKey(_ event: NSEvent) {
        guard let terminalView,
              let ctx = contextProvider?(),
              ctx.isAlive
        else { return }

        let settingsValues = settings.values
        guard settingsValues.inlineSuggestionEnabled
            || settingsValues.candidatePanelTrigger == .auto
            || candidatePanel.isVisible
        else {
            clearUI()
            return
        }

        guard isForegroundInteractiveShell(
            agentKind: ctx.agentKind,
            trackedAgentPID: ctx.trackedAgentPID,
            foregroundPID: ctx.foregroundPID
        ), !terminalView.hasMarkedText() else {
            clearUI()
            return
        }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || modifiers.contains(.control) {
            clearUI()
            return
        }

        let keyCode = event.keyCode
        let isDelete = (keyCode == KeyCode.delete || keyCode == KeyCode.forwardDelete)
        let hasPrintable = event.characters?.unicodeScalars.contains {
            $0.value >= 0x20 && $0.value != 0x7F
        } ?? false
        guard isDelete || hasPrintable else {
            if keyCode == KeyCode.leftArrow
                || keyCode == KeyCode.rightArrow
                || keyCode == KeyCode.downArrow
                || keyCode == KeyCode.upArrow
                || keyCode == KeyCode.escape
            {
                clearUI()
            }
            return
        }

        // Immediately hide stale ghost text so it never overlaps the newly typed character
        // during the ~20ms PTY echo round-trip.
        terminalView.inlineSuggestionOverlay.hide()
        currentInlineSuggestion = nil
        scheduleRefresh(initialDelayMs: 20, retryIfUnchanged: true)
    }

    // MARK: - Async Off-MainActor Suggestion Refresh

    private func scheduleRefresh(initialDelayMs: UInt64, retryIfUnchanged: Bool) {
        let previousLine = lastAutocompleteInputLine
        refreshGeneration &+= 1
        let generation = refreshGeneration

        autocompleteTask?.cancel()
        autocompleteTask = Task { @MainActor [weak self] in
            if initialDelayMs > 0 {
                try? await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
            }
            guard !Task.isCancelled, let self, self.refreshGeneration == generation else { return }

            var captured = self.captureEditableInput()
            if retryIfUnchanged, captured == nil || captured?.inputLine == previousLine {
                try? await Task.sleep(nanoseconds: 65_000_000)
                guard !Task.isCancelled, self.refreshGeneration == generation else { return }
                captured = self.captureEditableInput()
            }

            guard let captured else {
                self.lastAutocompleteInputLine = nil
                self.clearUI()
                return
            }

            self.lastAutocompleteInputLine = captured.inputLine
            let allowPhonetic = self.settings.values.tabToResolvePaths
            let fgPID = captured.foregroundPID
            let fallbackWD = captured.workingDirectory

            let resolvedWD: String = await Task.detached(priority: .userInitiated) {
                if let fgPID, fgPID > 1,
                   let kernelCwd = ProcessInspector.workingDirectory(pid: fgPID),
                   TerminalLaunchConfiguration.isUsableDirectory(kernelCwd)
                {
                    return kernelCwd
                }
                return fallbackWD
            }.value

            guard !Task.isCancelled, self.refreshGeneration == generation else { return }
            self.lastResolvedWorkingDirectory = resolvedWD

            let result = await self.engine.suggestAsync(
                for: captured.inputLine,
                workingDirectory: resolvedWD,
                allowPhoneticPaths: allowPhonetic
            )

            // Stale-input & cancellation guard: verify the user's input line has not changed
            // while off-MainActor filesystem path resolution was running.
            guard !Task.isCancelled, self.refreshGeneration == generation else { return }
            guard let terminalView = self.terminalView,
                  let latest = self.captureEditableInput(),
                  latest.inputLine == captured.inputLine
            else {
                return
            }

            self.lastAutocompleteResult = result

            let settingsValues = self.settings.values
            let theme = self.themeManager.activeTheme
            if settingsValues.inlineSuggestionEnabled,
               let inline = result.inlineSuggestion,
               let suffix = inline.inlineGhostSuffix,
               !suffix.isEmpty
            {
                self.currentInlineSuggestion = inline
                terminalView.inlineSuggestionOverlay.show(
                    suffix: suffix,
                    geometry: latest.geometry,
                    in: latest.overlayBounds,
                    theme: theme,
                    settings: settingsValues
                )
            } else {
                self.currentInlineSuggestion = nil
                terminalView.inlineSuggestionOverlay.hide()
            }

            if (self.candidatePanel.isVisible || settingsValues.candidatePanelTrigger == .auto),
               let window = terminalView.window
            {
                if result.candidates.isEmpty {
                    self.candidatePanel.dismiss()
                } else {
                    self.candidatePanel.show(
                        candidates: result.candidates,
                        anchoredToScreenRect: terminalView.cursorScreenRect(),
                        parentWindow: window,
                        theme: theme
                    )
                }
            }
        }
    }

    private struct CapturedShellInput {
        let inputLine: String
        let geometry: CursorCellGeometry
        let overlayBounds: NSRect
        let foregroundPID: pid_t?
        let workingDirectory: String
    }

    private func captureEditableInput() -> CapturedShellInput? {
        guard let terminalView,
              let ctx = contextProvider?(),
              ctx.isAlive,
              isForegroundInteractiveShell(
                  agentKind: ctx.agentKind,
                  trackedAgentPID: ctx.trackedAgentPID,
                  foregroundPID: ctx.foregroundPID
              ),
              !terminalView.hasMarkedText(),
              !ctx.isScrolledIntoHistory
        else {
            return nil
        }

        let coordinateView = overlayCoordinateView(for: terminalView)
        let geometry = terminalView.cursorCellGeometry(surface: ctx.surface, in: coordinateView)
        guard let inputLine = readCurrentShellInputLine(in: ctx, cursorColumn: geometry.cursorColumn),
              !inputLine.trimmingCharacters(in: .whitespaces).isEmpty
        else {
            return nil
        }

        return CapturedShellInput(
            inputLine: inputLine,
            geometry: geometry,
            overlayBounds: coordinateView.bounds,
            foregroundPID: ctx.foregroundPID,
            workingDirectory: ctx.workingDirectory
        )
    }

    private func readCurrentShellInputLine(
        in ctx: SessionContext,
        cursorColumn: Int?
    ) -> String? {
        guard let surface = ctx.surface, !ctx.isScrolledIntoHistory else { return nil }
        guard let tail = surface.readScreenText(fromRow: ctx.activeViewportStartRow) else { return nil }
        return ShellScreenLineExtractor.extractShellInputLine(
            fromScreenText: tail,
            cursorColumn: cursorColumn
        )
    }

    private func scheduleTabPathResolution(
        expectedInputLine: String,
        foregroundPID: pid_t?,
        fallbackWD: String,
        alsoTriggerPanelOnMiss: Bool
    ) {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        autocompleteTask?.cancel()

        autocompleteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolvedWD: String = await Task.detached(priority: .userInitiated) {
                if let foregroundPID, foregroundPID > 1,
                   let kernelCwd = ProcessInspector.workingDirectory(pid: foregroundPID),
                   TerminalLaunchConfiguration.isUsableDirectory(kernelCwd)
                {
                    return kernelCwd
                }
                return fallbackWD
            }.value

            guard !Task.isCancelled, self.refreshGeneration == generation else { return }
            self.lastResolvedWorkingDirectory = resolvedWD

            let resolved = await self.engine.resolvePathOnTabAsync(
                inputLine: expectedInputLine,
                workingDirectory: resolvedWD
            )

            guard !Task.isCancelled,
                  self.refreshGeneration == generation,
                  let terminalView = self.terminalView,
                  let latest = self.captureEditableInput(),
                  latest.inputLine == expectedInputLine
            else { return }

            if resolved.count == 1, let only = resolved.first {
                self.acceptCandidate(only)
                return
            }
            if resolved.count > 1, let window = terminalView.window {
                terminalView.inlineSuggestionOverlay.hide()
                self.currentInlineSuggestion = nil
                self.candidatePanel.show(
                    candidates: resolved,
                    anchoredToScreenRect: terminalView.cursorScreenRect(),
                    parentWindow: window,
                    theme: self.themeManager.activeTheme
                )
                return
            }

            if alsoTriggerPanelOnMiss, let window = terminalView.window {
                let result = await self.engine.suggestAsync(
                    for: expectedInputLine,
                    workingDirectory: resolvedWD,
                    allowPhoneticPaths: true
                )
                guard !Task.isCancelled,
                      self.refreshGeneration == generation,
                      let currentTerminal = self.terminalView,
                      let currentLatest = self.captureEditableInput(),
                      currentLatest.inputLine == expectedInputLine
                else { return }

                self.lastAutocompleteInputLine = expectedInputLine
                self.lastAutocompleteResult = result
                if !result.candidates.isEmpty {
                    self.candidatePanel.show(
                        candidates: result.candidates,
                        anchoredToScreenRect: currentTerminal.cursorScreenRect(),
                        parentWindow: window,
                        theme: self.themeManager.activeTheme
                    )
                    return
                }
                _ = currentTerminal.sendKey(TerminalKeyPress(.tab))
                return
            }

            // No phonetic/typo path match: forward native Tab to the interactive shell.
            _ = terminalView.sendKey(TerminalKeyPress(.tab))
        }
    }

    private func scheduleExplicitPanelRefresh(
        expectedInputLine: String,
        foregroundPID: pid_t?,
        fallbackWD: String,
        allowPhonetic: Bool,
        fallbackKey: TerminalKey
    ) {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        autocompleteTask?.cancel()

        autocompleteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolvedWD: String = await Task.detached(priority: .userInitiated) {
                if let foregroundPID, foregroundPID > 1,
                   let kernelCwd = ProcessInspector.workingDirectory(pid: foregroundPID),
                   TerminalLaunchConfiguration.isUsableDirectory(kernelCwd)
                {
                    return kernelCwd
                }
                return fallbackWD
            }.value

            guard !Task.isCancelled, self.refreshGeneration == generation else { return }
            self.lastResolvedWorkingDirectory = resolvedWD

            let result = await self.engine.suggestAsync(
                for: expectedInputLine,
                workingDirectory: resolvedWD,
                allowPhoneticPaths: allowPhonetic
            )

            guard !Task.isCancelled,
                  self.refreshGeneration == generation,
                  let terminalView = self.terminalView,
                  let window = terminalView.window,
                  let latest = self.captureEditableInput(),
                  latest.inputLine == expectedInputLine
            else { return }

            self.lastAutocompleteInputLine = expectedInputLine
            self.lastAutocompleteResult = result
            if !result.candidates.isEmpty {
                self.candidatePanel.show(
                    candidates: result.candidates,
                    anchoredToScreenRect: terminalView.cursorScreenRect(),
                    parentWindow: window,
                    theme: self.themeManager.activeTheme
                )
            } else {
                // Do not swallow Escape/Tab when Mewty has no candidates to show.
                _ = terminalView.sendKey(TerminalKeyPress(fallbackKey))
            }
        }
    }

    private func overlayCoordinateView(for terminalView: MewtyTerminalView) -> NSView {
        terminalView.inlineSuggestionOverlay.superview ?? terminalView
    }

    private func acceptCandidate(_ candidate: AutocompleteCandidate) {
        clearUI()
        guard let terminalView else { return }
        for _ in 0 ..< candidate.replaceBackspaces {
            _ = terminalView.sendKey(TerminalKeyPress(.backspace))
        }
        if !candidate.insertText.isEmpty {
            _ = terminalView.paste(text: candidate.insertText)
            if candidate.insertText.hasSuffix("/") || candidate.insertText.hasSuffix(" ") {
                scheduleRefresh(initialDelayMs: 40, retryIfUnchanged: true)
            }
        }
    }

    private func matchesAcceptKey(keyCode: UInt16, setting: AcceptSuggestionKey) -> Bool {
        switch setting {
        case .tab: keyCode == KeyCode.tab
        case .rightArrow: keyCode == KeyCode.rightArrow
        case .tabOrRightArrow: keyCode == KeyCode.tab || keyCode == KeyCode.rightArrow
        }
    }
}

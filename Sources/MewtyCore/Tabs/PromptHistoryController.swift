import Foundation
import GhosttyTerminal

/// Owns per-tab prompt history, authoritative Hook/Transcript deduplication,
/// live screen submission hints, prompt scrollback quick-jump with Ghostty search highlight,
/// and L1 subagent scrollback jump + highlight auto-dismissal.
@MainActor
public final class PromptHistoryController {
    private struct LiveSubmissionHint {
        let text: String
        let preview: String
        let anchorRow: UInt?
        let timestamp: Date
    }

    private struct ActiveSearchJump {
        let generation: UInt64
        var currentNeedle: String
        var remainingNeedles: [String]
        let navigateAction: String
        let navigationSteps: Int
        let fallbackAnchorRow: UInt?
        let highlightSeconds: Double
        var didNavigate: Bool = false
    }

    private static let maxPromptHistoryCount = 200
    private static let maxLiveSubmissionHints = 8
    private static let crossSourceMergeWindowSeconds: TimeInterval = 20.0

    public private(set) var entries: [PromptHistoryEntry] = []

    private var pendingSubmittedPromptText: String?
    private var liveSubmissionHints: [LiveSubmissionHint] = []
    private var activeSearchJump: ActiveSearchJump?
    private var isGhosttySearchActive = false
    private var searchGeneration: UInt64 = 0
    private nonisolated(unsafe) var clearSearchHighlightTask: Task<Void, Never>?

    public init() {}

    deinit {
        clearSearchHighlightTask?.cancel()
    }

    // MARK: - Live Screen Submission Hints (Internal Only — Never Pollutes `entries`)

    /// Extracts the active user input line from the tail of the visible screen immediately
    /// before Enter is dispatched, delegating to `ShellScreenLineExtractor`.
    public static func extractInputPrompt(fromScreenTail screenTail: String, agentKind: AgentKind) -> String? {
        ShellScreenLineExtractor.extractSubmittedPromptLine(
            fromScreenTail: screenTail,
            isShellPrompt: agentKind == .shell
        )
    }

    /// Records the visible agent input line right before Return solely as an internal
    /// `pendingSubmittedPromptText` (for exit-command & zero-hook turn detection) plus an
    /// optional row anchor hint that attaches once the authoritative Hook/Transcript prompt arrives.
    /// Does NOT insert unconfirmed `.terminalInput` text into `entries`.
    @discardableResult
    public func recordPendingSubmission(
        fromScreenTail screenTail: String?,
        agentKind: AgentKind,
        anchorRow: UInt?
    ) -> String? {
        guard agentKind != .shell,
              let screenTail,
              let promptText = Self.extractInputPrompt(fromScreenTail: screenTail, agentKind: agentKind)
        else {
            pendingSubmittedPromptText = nil
            return nil
        }

        pendingSubmittedPromptText = promptText
        let hint = LiveSubmissionHint(
            text: promptText,
            preview: PromptHistoryEntry.makePreview(from: promptText),
            anchorRow: anchorRow,
            timestamp: Date()
        )
        liveSubmissionHints.append(hint)
        if liveSubmissionHints.count > Self.maxLiveSubmissionHints {
            liveSubmissionHints.removeFirst(liveSubmissionHints.count - Self.maxLiveSubmissionHints)
        }
        return promptText
    }

    public func consumePendingSubmittedPrompt() -> String? {
        let value = pendingSubmittedPromptText
        pendingSubmittedPromptText = nil
        return value
    }

    public func clearPendingSubmittedPrompt() {
        pendingSubmittedPromptText = nil
    }

    /// Clears all recorded prompt entries and pending search state (used when switching to a
    /// different Agent session or starting a fresh Agent run in the same tab).
    @discardableResult
    public func reset() -> Bool {
        let hadEntries = !entries.isEmpty
        entries.removeAll()
        liveSubmissionHints.removeAll()
        pendingSubmittedPromptText = nil
        cancelSearchHighlight()
        return hadEntries
    }

    // MARK: - Prompt Deduplication & Merging

    /// Merges incoming prompt entries while:
    /// 1. Deduplicating against FULL history by exact `id` (safe for bulk transcript backfills).
    /// 2. Allowing cross-source upgrades within 20s across recent entries:
    ///    - `.terminalInput` -> `.hook` or `.transcript` (exact or truncated-prefix match)
    ///    - `.hook` <-> `.transcript` (bidirectional exact preview match so Hook/kqueue races never duplicate)
    /// 3. Attaching any matching live submission `anchorRow` hint onto authoritative entries.
    @discardableResult
    public func merge(_ incoming: [PromptHistoryEntry]) -> Bool {
        guard !incoming.isEmpty else { return false }
        var changed = false

        var indexByID: [String: Int] = Dictionary(minimumCapacity: entries.count)
        for (idx, existing) in entries.enumerated() {
            indexByID[existing.id] = idx
        }

        for rawEntry in incoming {
            let trimmed = rawEntry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            var entry = rawEntry
            if entry.anchorRow == nil, entry.source != .terminalInput {
                entry.anchorRow = consumeMatchingAnchorHint(for: entry)
            }

            // 1. Exact ID match across full history: upgrade metadata if richer while preserving anchorRow.
            if let idx = indexByID[entry.id] {
                var existing = entries[idx]
                if existing.anchorRow == nil, let anchor = entry.anchorRow {
                    existing.anchorRow = anchor
                    entries[idx] = existing
                    changed = true
                }
                if entry.text.count > existing.text.count {
                    existing.text = entry.text
                    existing.preview = entry.preview
                    existing.source = entry.source
                    entries[idx] = existing
                    changed = true
                }
                continue
            }

            // 2. Cross-source deduplication (recent tail window):
            //    - `.terminalInput` -> `.hook` or `.transcript` (exact or truncated-prefix match within 20s)
            //    - `.hook` <-> `.transcript` (exact preview match within 20s; `.transcript` stays canonical)
            //    Never merges two `.terminalInput`, two `.hook`, or two `.transcript` entries.
            let recentRangeStart = max(0, entries.count - 6)
            if entry.source != .terminalInput,
               let matchIdx = entries[recentRangeStart...].firstIndex(where: { existing in
                   guard existing.source != entry.source else { return false }
                   let delta = abs(existing.timestamp.timeIntervalSince(entry.timestamp))
                   guard delta < Self.crossSourceMergeWindowSeconds else { return false }

                   if existing.source == .terminalInput {
                       return existing.preview == entry.preview
                           || entry.preview.hasPrefix(existing.preview)
                           || entry.text.hasPrefix(existing.text)
                   }
                   if (existing.source == .hook && entry.source == .transcript)
                       || (existing.source == .transcript && entry.source == .hook)
                   {
                       return existing.preview == entry.preview
                   }
                   return false
               })
            {
                let existing = entries[matchIdx]
                let mergedAnchor = existing.anchorRow ?? entry.anchorRow
                // Keep `.transcript` as canonical when Hook arrives after Transcript.
                let preferIncoming = (entry.source == .transcript) || (existing.source == .terminalInput)
                let preferredID = preferIncoming ? entry.id : existing.id
                let preferredSource = preferIncoming ? entry.source : existing.source
                let preferredTimestamp = preferIncoming ? entry.timestamp : existing.timestamp
                let useIncomingText = entry.text.count >= existing.text.count

                let upgraded = PromptHistoryEntry(
                    id: preferredID,
                    text: useIncomingText ? entry.text : existing.text,
                    preview: useIncomingText ? entry.preview : existing.preview,
                    timestamp: preferredTimestamp,
                    source: preferredSource,
                    anchorRow: mergedAnchor,
                    agentKind: entry.agentKind != .shell ? entry.agentKind : existing.agentKind
                )
                if entries[matchIdx] != upgraded {
                    indexByID.removeValue(forKey: existing.id)
                    entries[matchIdx] = upgraded
                    indexByID[upgraded.id] = matchIdx
                    changed = true
                }
                continue
            }

            let newIndex = entries.count
            entries.append(entry)
            indexByID[entry.id] = newIndex
            changed = true
        }

        if entries.count > Self.maxPromptHistoryCount {
            let overflow = entries.count - Self.maxPromptHistoryCount
            entries.removeFirst(overflow)
        }
        return changed
    }

    // MARK: - Prompt & Subagent Scrollback Quick Jump + Highlight

    @discardableResult
    public func jumpToPrompt(
        id promptID: String,
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface? = nil,
        settings: MewtySettingsValues
    ) -> Bool {
        guard let targetIndex = entries.firstIndex(where: { $0.id == promptID }) else { return false }
        let entry = entries[targetIndex]

        resetActiveSearch(in: terminalView, surface: surface)
        terminalView.focusTerminal()

        let needles = entry.searchNeedles
        guard let primaryNeedle = needles.first, !primaryNeedle.isEmpty else {
            return scrollToAnchorRow(entry.anchorRow, in: terminalView, surface: surface)
        }

        // Compute occurrence rank among identical prompts so repeated short prompts (e.g. "继续")
        // step toward the specific occurrence rather than always landing on the newest match.
        let matchingIndices = entries.indices.filter {
            entries[$0].searchNeedle.caseInsensitiveCompare(primaryNeedle) == .orderedSame
        }
        let stepFromNewest: Int
        if let posInMatches = matchingIndices.firstIndex(of: targetIndex) {
            stepFromNewest = matchingIndices.count - posInMatches
        } else {
            stepFromNewest = 1
        }

        // Ghostty's `navigate_search:next` starts from the bottom-most (newest) match and walks
        // upward into scrollback (`previous` walks downward from top). Walking from the newest
        // match by `stepFromNewest` lands accurately on both single and repeated prompts.
        let navigateAction = (matchingIndices.count > 1) ? "navigate_search:next" : "navigate_search:previous"
        let navigationSteps = (matchingIndices.count > 1) ? stepFromNewest : 1

        return startScrollbackSearch(
            needles: needles,
            navigateAction: navigateAction,
            navigationSteps: navigationSteps,
            fallbackAnchorRow: entry.anchorRow,
            in: terminalView,
            surface: surface,
            highlightSeconds: settings.promptJumpHighlightSeconds
        )
    }

    /// Builds ordered display-column-capped fallback search needles for a clicked `SubagentNode`
    /// in priority order: `task` -> non-generic `name` -> `activity` -> `id`, handling 2-cell
    /// CJK/Emoji widths cleanly so wrapped TUI lines still match reliably in Ghostty scrollback.
    public static func searchNeedles(for node: SubagentNode) -> [String] {
        var fragments: [String] = []
        if let task = node.task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
            fragments.append(task)
        }
        if let name = Optional(node.name.trimmingCharacters(in: .whitespacesAndNewlines)),
           !name.isEmpty,
           name.caseInsensitiveCompare("Subagent") != .orderedSame
        {
            fragments.append(name)
        }
        if let activity = node.activity?.trimmingCharacters(in: .whitespacesAndNewlines), !activity.isEmpty {
            fragments.append(activity)
        }
        let trimmedID = node.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty {
            fragments.append(trimmedID)
        }

        var needles: [String] = []
        for fragment in fragments {
            for candidate in PromptHistoryEntry.makeSearchNeedles(from: fragment) {
                if !needles.contains(candidate) {
                    needles.append(candidate)
                }
            }
        }
        return needles
    }

    /// Selects the highest-signal search query for a clicked `SubagentNode` in priority order:
    /// display-column-capped `task` -> non-generic `name` -> `activity` -> `id`.
    public static func searchQuery(for node: SubagentNode) -> String? {
        searchNeedles(for: node).first
    }

    /// L1 subagent click jump: focuses the tab's terminal and searches scrollback for the most
    /// recent mention of `node` using display-column-aware fallback needles, highlighting briefly
    /// before clearing search chrome.
    @discardableResult
    public func jumpToSubagent(
        _ node: SubagentNode,
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface? = nil,
        settings: MewtySettingsValues
    ) -> Bool {
        let needles = Self.searchNeedles(for: node)
        guard !needles.isEmpty else { return false }

        resetActiveSearch(in: terminalView, surface: surface)
        terminalView.focusTerminal()

        return startScrollbackSearch(
            needles: needles,
            navigateAction: "navigate_search:next",
            navigationSteps: 1,
            fallbackAnchorRow: nil,
            in: terminalView,
            surface: surface,
            highlightSeconds: settings.promptJumpHighlightSeconds
        )
    }

    public func handleSearchTotalUpdated(
        _ total: Int?,
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface? = nil,
        highlightSeconds: Double
    ) {
        guard var jump = activeSearchJump, jump.generation == searchGeneration else { return }
        guard !jump.didNavigate else { return }
        guard let total else { return }

        if total > 0 {
            jump.didNavigate = true
            activeSearchJump = jump

            let steps = min(max(1, jump.navigationSteps), total)
            for _ in 0 ..< steps {
                _ = performBindingAction(jump.navigateAction, in: terminalView, surface: surface)
            }

            let effectiveSeconds = max(0.5, highlightSeconds > 0 ? highlightSeconds : jump.highlightSeconds)
            let delayNs = UInt64(effectiveSeconds * 1_000_000_000)
            let expectedGeneration = jump.generation
            clearSearchHighlightTask?.cancel()
            clearSearchHighlightTask = Task { @MainActor [weak self, weak terminalView, weak surface] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled,
                      let self,
                      self.searchGeneration == expectedGeneration,
                      let terminalView
                else { return }
                self.clearSearchHighlightTask = nil
                self.activeSearchJump = nil
                self.isGhosttySearchActive = false
                _ = self.performBindingAction("end_search", in: terminalView, surface: surface)
            }
            return
        }

        // `total == 0`: try the next shorter candidate needle (handles narrow/boxed TUI wraps)
        // before falling back to any recorded `anchorRow`.
        if !jump.remainingNeedles.isEmpty {
            let nextNeedle = jump.remainingNeedles.removeFirst()
            let fallbackRow = jump.fallbackAnchorRow
            let remaining = jump.remainingNeedles
            let navAction = jump.navigateAction
            let navSteps = jump.navigationSteps
            let seconds = jump.highlightSeconds

            resetActiveSearch(in: terminalView, surface: surface)
            _ = startScrollbackSearch(
                needles: [nextNeedle] + remaining,
                navigateAction: navAction,
                navigationSteps: navSteps,
                fallbackAnchorRow: fallbackRow,
                in: terminalView,
                surface: surface,
                highlightSeconds: seconds
            )
            return
        }

        // All candidate needles missed: close Ghostty search cleanly and fall back to anchorRow.
        let fallbackRow = jump.fallbackAnchorRow
        activeSearchJump = nil
        isGhosttySearchActive = false
        _ = performBindingAction("end_search", in: terminalView, surface: surface)
        _ = scrollToAnchorRow(fallbackRow, in: terminalView, surface: surface)
    }

    public func handleSearchEnded() {
        isGhosttySearchActive = false
        activeSearchJump = nil
    }

    public func cancelTasks() {
        cancelSearchHighlight()
    }

    // MARK: - Private Helpers

    @discardableResult
    private func startScrollbackSearch(
        needles: [String],
        navigateAction: String,
        navigationSteps: Int,
        fallbackAnchorRow: UInt?,
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface?,
        highlightSeconds: Double
    ) -> Bool {
        guard let first = needles.first, !first.isEmpty else { return false }

        searchGeneration &+= 1
        let generation = searchGeneration
        activeSearchJump = ActiveSearchJump(
            generation: generation,
            currentNeedle: first,
            remainingNeedles: Array(needles.dropFirst()),
            navigateAction: navigateAction,
            navigationSteps: max(1, navigationSteps),
            fallbackAnchorRow: fallbackAnchorRow,
            highlightSeconds: max(0.5, highlightSeconds)
        )

        let ok = performBindingAction("search:\(first)", in: terminalView, surface: surface)
        if ok {
            isGhosttySearchActive = true
        } else {
            activeSearchJump = nil
            return scrollToAnchorRow(fallbackAnchorRow, in: terminalView, surface: surface)
        }
        return true
    }

    private func resetActiveSearch(
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface?
    ) {
        cancelSearchHighlight()
        if isGhosttySearchActive {
            isGhosttySearchActive = false
            _ = performBindingAction("end_search", in: terminalView, surface: surface)
        }
    }

    private func cancelSearchHighlight() {
        searchGeneration &+= 1
        clearSearchHighlightTask?.cancel()
        clearSearchHighlightTask = nil
        activeSearchJump = nil
    }

    @discardableResult
    private func performBindingAction(
        _ action: String,
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface?
    ) -> Bool {
        terminalView.performBindingAction(action)
            || (surface?.performBindingAction(action) ?? false)
    }

    @discardableResult
    private func scrollToAnchorRow(
        _ anchorRow: UInt?,
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface?
    ) -> Bool {
        guard let anchorRow else { return false }
        let targetRow: UInt = anchorRow > 2 ? anchorRow - 2 : 0
        if terminalView.scrollToRow(targetRow) {
            return true
        }
        return surface?.scrollToRow(targetRow) ?? false
    }

    private func consumeMatchingAnchorHint(for entry: PromptHistoryEntry) -> UInt? {
        guard !liveSubmissionHints.isEmpty else { return nil }
        let now = Date()
        liveSubmissionHints.removeAll { abs(now.timeIntervalSince($0.timestamp)) > Self.crossSourceMergeWindowSeconds }

        guard let idx = liveSubmissionHints.lastIndex(where: { hint in
            abs(entry.timestamp.timeIntervalSince(hint.timestamp)) <= Self.crossSourceMergeWindowSeconds
                && (entry.preview == hint.preview
                    || entry.preview.hasPrefix(hint.preview)
                    || entry.text.hasPrefix(hint.text))
        }) else {
            return nil
        }

        let matched = liveSubmissionHints.remove(at: idx)
        return matched.anchorRow
    }
}

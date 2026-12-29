import Foundation
import GhosttyTerminal

/// Owns per-tab prompt history, transcript deduplication, live screen submission hints,
/// prompt scrollback quick-jump with Ghostty search highlight, and L1 subagent scrollback
/// jump + highlight auto-dismissal.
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
        let currentNeedle: String
        var remainingNeedles: [String]
        let navigateAction: String
        let navigationSteps: Int
        let fallbackAnchorRow: UInt?
        let highlightSeconds: Double
        var didNavigate: Bool = false
    }

    private static let maxPromptHistoryCount = 200
    private static let maxEvictedIDs = 500
    private static let maxLiveSubmissionHints = 8
    private static let anchorHintMatchWindowSeconds: TimeInterval = 20.0

    public private(set) var entries: [PromptHistoryEntry] = []

    private var evictedPromptIDs: Set<String> = []
    private var primaryNeedleCacheByID: [String: String] = [:]
    private var pendingSubmittedPromptText: String?
    private var liveSubmissionHints: [LiveSubmissionHint] = []
    private var activeSearchJump: ActiveSearchJump?
    private var lastStartedSearchNeedle: String?
    private var isGhosttySearchActive = false
    private var searchGeneration: UInt64 = 0
    private nonisolated(unsafe) var clearSearchHighlightTask: Task<Void, Never>?

    public init() {}

    deinit {
        clearSearchHighlightTask?.cancel()
    }

    // MARK: - Live Screen Submission Hints (Internal Only — Never Pollutes `entries`)

    public static func extractInputPrompt(fromScreenTail screenTail: String, agentKind _: AgentKind) -> String? {
        TerminalScreenTextHelper.extractSubmittedPromptLine(fromScreenTail: screenTail)
    }

    /// Records the visible agent input line right before Return solely as an internal
    /// `pendingSubmittedPromptText` (for exit-command & screen turn detection) plus an
    /// optional row anchor hint that attaches once the authoritative transcript prompt arrives.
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

    /// Clears all recorded prompt entries and pending search state, ending any active Ghostty
    /// search highlight when `terminalView` is supplied.
    @discardableResult
    public func reset(
        in terminalView: MewtyTerminalView? = nil,
        surface: TerminalSurface? = nil
    ) -> Bool {
        let hadEntries = !entries.isEmpty
        entries.removeAll()
        evictedPromptIDs.removeAll()
        primaryNeedleCacheByID.removeAll()
        liveSubmissionHints.removeAll()
        pendingSubmittedPromptText = nil
        if let terminalView {
            resetActiveSearch(in: terminalView, surface: surface)
        } else {
            cancelSearchHighlight()
        }
        return hadEntries
    }

    // MARK: - Prompt Deduplication & Merging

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
            guard !evictedPromptIDs.contains(rawEntry.id) else { continue }

            var entry = rawEntry
            if entry.anchorRow == nil {
                entry.anchorRow = consumeMatchingAnchorHint(for: entry)
            }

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
                    primaryNeedleCacheByID.removeValue(forKey: existing.id)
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
            for evicted in entries.prefix(overflow) {
                evictedPromptIDs.insert(evicted.id)
                primaryNeedleCacheByID.removeValue(forKey: evicted.id)
            }
            if evictedPromptIDs.count > Self.maxEvictedIDs {
                evictedPromptIDs.removeAll(keepingCapacity: true)
            }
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

        let matchingIndices = entries.indices.filter { idx in
            cachedPrimaryNeedle(for: entries[idx]).caseInsensitiveCompare(primaryNeedle) == .orderedSame
        }
        let stepFromNewest: Int
        if let posInMatches = matchingIndices.firstIndex(of: targetIndex) {
            stepFromNewest = matchingIndices.count - posInMatches
        } else {
            stepFromNewest = 1
        }

        // Ghostty's `navigate_search:previous` starts from the top (oldest) match — ensuring a
        // unique user prompt jumps to the original prompt above any later assistant quotes.
        // For repeated identical prompts (`matchingIndices.count > 1`), walk upward from the
        // bottom-most (newest) match via `navigate_search:next` by `stepFromNewest`.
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

    public static func searchNeedles(for node: SubagentNode) -> [String] {
        var fragments: [String] = []
        if let task = node.task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
            fragments.append(task)
        }
        let trimmedName = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty, trimmedName.caseInsensitiveCompare("Subagent") != .orderedSame {
            fragments.append(trimmedName)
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

    public static func searchQuery(for node: SubagentNode) -> String? {
        searchNeedles(for: node).first
    }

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

    /// Records the needle Ghostty most recently confirmed via `GHOSTTY_ACTION_START_SEARCH`,
    /// preventing stale async `search_total` callbacks from earlier jumps from misattributing.
    public func handleSearchStarted(needle: String?) {
        lastStartedSearchNeedle = needle
    }

    public func handleSearchTotalUpdated(
        _ total: Int?,
        in terminalView: MewtyTerminalView,
        surface: TerminalSurface? = nil,
        highlightSeconds: Double
    ) {
        guard var jump = activeSearchJump, jump.generation == searchGeneration else { return }
        if let observedNeedle = lastStartedSearchNeedle, observedNeedle != jump.currentNeedle {
            return
        }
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
                self.lastStartedSearchNeedle = nil
                self.isGhosttySearchActive = false
                _ = self.performBindingAction("end_search", in: terminalView, surface: surface)
            }
            return
        }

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

        let fallbackRow = jump.fallbackAnchorRow
        activeSearchJump = nil
        lastStartedSearchNeedle = nil
        isGhosttySearchActive = false
        _ = performBindingAction("end_search", in: terminalView, surface: surface)
        _ = scrollToAnchorRow(fallbackRow, in: terminalView, surface: surface)
    }

    public func handleSearchEnded() {
        // Ignore a delayed `end_search` belonging to an earlier search if a new search is pending.
        guard activeSearchJump == nil || lastStartedSearchNeedle == nil else {
            return
        }
        isGhosttySearchActive = false
        activeSearchJump = nil
        lastStartedSearchNeedle = nil
    }

    public func cancelTasks() {
        cancelSearchHighlight()
    }

    // MARK: - Private Helpers

    private func cachedPrimaryNeedle(for entry: PromptHistoryEntry) -> String {
        if let cached = primaryNeedleCacheByID[entry.id] {
            return cached
        }
        let needle = entry.searchNeedle
        primaryNeedleCacheByID[entry.id] = needle
        return needle
    }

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
        // Mark search active BEFORE invoking `performBindingAction` so synchronous callbacks
        // that close search on miss cannot be clobbered afterward.
        isGhosttySearchActive = true

        let ok = performBindingAction("search:\(first)", in: terminalView, surface: surface)
        if !ok {
            isGhosttySearchActive = false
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
            lastStartedSearchNeedle = nil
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
        liveSubmissionHints.removeAll { abs(now.timeIntervalSince($0.timestamp)) > Self.anchorHintMatchWindowSeconds }

        // FIFO (`firstIndex`) preserves chronological anchor matching for repeated identical prompts.
        guard let idx = liveSubmissionHints.firstIndex(where: { hint in
            abs(entry.timestamp.timeIntervalSince(hint.timestamp)) <= Self.anchorHintMatchWindowSeconds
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

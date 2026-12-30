import Foundation

/// Something the agent's files said about its subagents.
public enum SubagentEvent: Equatable, Sendable {
    /// `transcriptPath` must already be canonical, because it identifies the subagent.
    case updated(SubagentUpdate)
    case allFinished(Date)
    /// A subagent's own log was found or, once following is under way, created or written to.
    case logFile(id: String, path: String, modifiedAt: Date?)
}

/// The subagents of one tab, and whether the sidebar shows them expanded.
///
/// Turns the events reported by `AgentLogFollower` into one stable node per subagent, however many
/// IDs and files it is mentioned under. Does no I/O of its own.
@MainActor
public final class SubagentTracker {
    public static let defaultMaxFinishedNodes = 64
    /// How long after a subagent finishes its final log lines may still reach disk.
    private static let finishedWriteGraceSeconds: TimeInterval = 2

    public private(set) var nodes: [SubagentNode] = []
    public private(set) var isExpanded = true

    /// Called when events or the auto-collapse timer changed something. Methods that change the
    /// tracker on the caller's behalf return whether they did instead.
    public var onChange: (() -> Void)?

    /// Delay before collapsing the tree once every subagent finished; `0` collapses at once.
    private let autoCollapseDelaySeconds: TimeInterval
    /// Delay before a finished subagent disappears from the left tab rail (still retained in
    /// `nodes` for Details -> Info history); `0` hides immediately.
    private let finishedRailRetentionSeconds: TimeInterval
    /// How many finished subagents are kept. Active ones are never dropped.
    private let maxFinishedNodes: Int

    private var aliasToCanonicalID: [String: String] = [:]
    /// What the user last chose by hand, which automatic expanding and collapsing respect.
    private var pinnedExpansion: Bool?
    private var autoCollapseTask: Task<Void, Never>?
    private var hideDeadlinesByID: [String: ContinuousClock.Instant] = [:]
    private var hideFinishedTask: Task<Void, Never>?

    public init(
        autoCollapseDelaySeconds: TimeInterval = 2.5,
        finishedRailRetentionSeconds: TimeInterval = 3.0,
        maxFinishedNodes: Int = SubagentTracker.defaultMaxFinishedNodes
    ) {
        self.autoCollapseDelaySeconds = autoCollapseDelaySeconds
        self.finishedRailRetentionSeconds = finishedRailRetentionSeconds
        self.maxFinishedNodes = max(1, maxFinishedNodes)
    }

    deinit {
        autoCollapseTask?.cancel()
        hideFinishedTask?.cancel()
    }

    // MARK: - Changes from the Agent's Files

    public func apply(_ events: [SubagentEvent], origin: LogEventOrigin) {
        let changed = reportingChange {
            for event in events {
                apply(event, origin: origin)
            }
        }
        if changed {
            onChange?()
        }
    }

    private func apply(_ event: SubagentEvent, origin: LogEventOrigin) {
        switch event {
        case let .updated(update):
            upsert(update, origin: origin)
        case let .allFinished(date):
            markAllFinished(at: date, origin: origin)
        case let .logFile(id, path, modifiedAt):
            noteLogFile(id: id, path: path, modifiedAt: modifiedAt, origin: origin)
        }
        pruneFinishedNodes()
        updateExpansion(origin: origin)
        scheduleFinishedHidingIfNeeded()
    }

    private func reportingChange(_ body: () -> Void) -> Bool {
        let previousNodes = nodes
        let wasExpanded = isExpanded
        body()
        return nodes != previousNodes || isExpanded != wasExpanded
    }

    // MARK: - Changes from the Session

    /// Expands or collapses the tree because the user asked to, which then stays that way.
    public func setExpanded(_ expanded: Bool) -> Bool {
        reportingChange {
            cancelAutoCollapse()
            pinnedExpansion = expanded
            isExpanded = expanded
        }
    }

    /// Records that the user has seen every current failure.
    public func acknowledgeErrors() -> Bool {
        reportingChange {
            for index in nodes.indices where nodes[index].hasUnseenError {
                nodes[index].state = .failed(seen: true)
                applyRailVisibility(forNodeAt: index, wasFinished: false, origin: .liveLog)
            }
            scheduleFinishedHidingIfNeeded()
        }
    }

    /// Ends every subagent because the agent running them exited.
    public func finishAll() -> Bool {
        reportingChange {
            apply(.allFinished(Date()), origin: .initialReplay)
        }
    }

    /// Clears live states (`.running`, `.waitingInput`, unseen errors) when transcript tracking is
    /// disabled so stale subagents cannot hold sleep assertions, attention badges, or close prompts,
    /// while preserving read-only history without advancing `finishedAt` (so re-enabling tracking can
    /// cleanly recover live activity).
    @discardableResult
    public func deactivateLiveStates() -> Bool {
        reportingChange {
            cancelAutoCollapse()
            cancelHideFinished()
            hideDeadlinesByID.removeAll()
            for index in nodes.indices {
                switch nodes[index].state {
                case .running, .waitingInput:
                    nodes[index].state = .done
                case .failed(seen: false):
                    nodes[index].state = .failed(seen: true)
                case .done, .failed(seen: true):
                    break
                }
                nodes[index].hiddenInRail = true
            }
        }
    }

    /// Forgets every subagent and how the user had the tree expanded.
    @discardableResult
    public func reset() -> Bool {
        reportingChange {
            cancelAutoCollapse()
            cancelHideFinished()
            hideDeadlinesByID.removeAll()
            nodes.removeAll()
            aliasToCanonicalID.removeAll()
            pinnedExpansion = nil
            isExpanded = true
        }
    }

    // MARK: - Applying Events

    private func upsert(_ update: SubagentUpdate, origin: LogEventOrigin) {
        let canonicalID = resolveOrCoalesceCanonicalID(for: update)

        if let idx = nodes.firstIndex(where: { $0.id == canonicalID }) {
            let wasFinishedWithoutAttention = nodes[idx].isFinished && !nodes[idx].needsAttention
            var existing = nodes[idx]

            if let name = update.name, !name.isEmpty, shouldReplaceName(existing: existing.name, with: name, id: canonicalID) {
                existing.name = name
            }
            if let task = update.task, !task.isEmpty {
                existing.task = task
            }
            if let path = update.transcriptPath {
                existing.transcriptPath = path
            }

            // A record no newer than the last finish is about a run that is over. All it can still
            // add is how that run ended, and only while no other has begun.
            let endsRun = update.change?.isFinish == true
            let isFromEndedRun = existing.finishedAt.map { update.timestamp <= $0 } ?? false
            if !isFromEndedRun || (existing.isFinished && endsRun) {
                if let activity = update.activity, !activity.isEmpty {
                    existing.activity = activity
                }
                if let change = update.change,
                   change != .unfinished || isResumed(existing, fileWrittenAt: update.timestamp, origin: origin)
                {
                    existing.state = existing.state.applying(change)
                }
                if endsRun {
                    existing.finishedAt = max(existing.finishedAt ?? update.timestamp, update.timestamp)
                }
            }

            if existing != nodes[idx] {
                existing.updatedAt = max(existing.updatedAt, update.timestamp)
                nodes[idx] = existing
            }
            applyRailVisibility(forNodeAt: idx, wasFinished: wasFinishedWithoutAttention, origin: origin)
        } else {
            let state = update.change.map(SubagentState.running.applying) ?? .running
            let hiddenImmediately = state.isFinished
                && !state.needsAttention
                && (origin == .initialReplay || finishedRailRetentionSeconds <= 0)
            nodes.append(SubagentNode(
                id: canonicalID,
                name: update.name ?? canonicalID,
                task: update.task,
                activity: update.activity,
                state: state,
                transcriptPath: update.transcriptPath,
                startedAt: update.timestamp,
                updatedAt: update.timestamp,
                finishedAt: state.isFinished ? update.timestamp : nil,
                hiddenInRail: hiddenImmediately
            ))
            if state.isFinished && !state.needsAttention && !hiddenImmediately {
                hideDeadlinesByID[canonicalID] = ContinuousClock.now.advanced(
                    by: .seconds(finishedRailRetentionSeconds)
                )
            }
        }
    }

    private func noteLogFile(id: String, path: String, modifiedAt: Date?, origin: LogEventOrigin) {
        let canonicalID = resolveAlias(id)
        guard let idx = nodes.firstIndex(where: { $0.id == canonicalID }) else {
            // A log that was already there and that nothing else mentions is from an earlier run.
            upsert(SubagentUpdate(
                id: canonicalID,
                change: origin == .initialReplay ? .finished(isError: false) : .started,
                transcriptPath: path,
                timestamp: modifiedAt ?? Date()
            ), origin: origin)
            return
        }

        nodes[idx].transcriptPath = path
        if isResumed(nodes[idx], fileWrittenAt: modifiedAt ?? Date(), origin: origin) {
            nodes[idx].state = .running
            nodes[idx].hiddenInRail = false
            hideDeadlinesByID.removeValue(forKey: nodes[idx].id)
            nodes[idx].updatedAt = max(nodes[idx].updatedAt, modifiedAt ?? Date())
        }
    }

    /// Whether one of a finished subagent's files was written because it was resumed. Directory
    /// scans also report writes from before it finished and from when it wrapped up.
    private func isResumed(_ node: SubagentNode, fileWrittenAt date: Date, origin: LogEventOrigin) -> Bool {
        guard origin == .liveLog, node.isFinished else { return false }
        return date.timeIntervalSince(node.updatedAt) > Self.finishedWriteGraceSeconds
    }

    private func markAllFinished(at date: Date, origin: LogEventOrigin) {
        for index in nodes.indices {
            let wasFinishedWithoutAttention = nodes[index].isFinished && !nodes[index].needsAttention
            if !nodes[index].isFinished {
                nodes[index].state = .done
                nodes[index].updatedAt = max(nodes[index].updatedAt, date)
                nodes[index].finishedAt = max(nodes[index].finishedAt ?? date, date)
            }
            applyRailVisibility(forNodeAt: index, wasFinished: wasFinishedWithoutAttention, origin: origin)
        }
    }

    // MARK: - One Node per Subagent

    private func resolveOrCoalesceCanonicalID(for update: SubagentUpdate) -> String {
        // 1. If the incoming ID is already registered as an alias of an existing canonical ID, reuse it.
        if let mapped = aliasToCanonicalID[update.id] {
            for alias in update.aliasIDs where alias != mapped {
                aliasToCanonicalID[alias] = mapped
                promoteExistingNode(fromOldID: alias, toCanonicalID: mapped)
            }
            return mapped
        }

        let canonicalID = update.id

        // 2. If any declared alias currently exists as a node (e.g. provisional call ID created
        //    before `agentId` / `conversationId` was known), promote that node in-place.
        for alias in update.aliasIDs where alias != canonicalID {
            aliasToCanonicalID[alias] = canonicalID
            promoteExistingNode(fromOldID: alias, toCanonicalID: canonicalID)
        }

        // 3. Coalesce by canonical transcript path.
        if !nodes.contains(where: { $0.id == canonicalID }),
           let transcriptPath = update.transcriptPath,
           let byPath = nodes.first(where: { $0.transcriptPath == transcriptPath })
        {
            aliasToCanonicalID[byPath.id] = canonicalID
            promoteExistingNode(fromOldID: byPath.id, toCanonicalID: canonicalID)
        }

        return canonicalID
    }

    private func promoteExistingNode(fromOldID oldID: String, toCanonicalID newID: String) {
        guard oldID != newID else { return }

        if let oldIndex = nodes.firstIndex(where: { $0.id == oldID }) {
            let oldNode = nodes[oldIndex]
            if let existingNewIndex = nodes.firstIndex(where: { $0.id == newID }) {
                var target = nodes[existingNewIndex]
                if shouldReplaceName(existing: target.name, with: oldNode.name, id: newID) {
                    target.name = oldNode.name
                }
                if target.task == nil { target.task = oldNode.task }
                if target.activity == nil { target.activity = oldNode.activity }
                if target.transcriptPath == nil { target.transcriptPath = oldNode.transcriptPath }
                target.startedAt = min(target.startedAt, oldNode.startedAt)

                target.state = oldNode.updatedAt > target.updatedAt
                    ? .merging(later: oldNode.state, earlier: target.state)
                    : .merging(later: target.state, earlier: oldNode.state)
                target.updatedAt = max(target.updatedAt, oldNode.updatedAt)
                target.finishedAt = [target.finishedAt, oldNode.finishedAt].compactMap(\.self).max()
                target.hiddenInRail = target.isFinished && !target.needsAttention && target.hiddenInRail && oldNode.hiddenInRail

                nodes[existingNewIndex] = target
                nodes.remove(at: oldIndex)
            } else {
                nodes[oldIndex] = SubagentNode(
                    id: newID,
                    name: oldNode.name,
                    task: oldNode.task,
                    activity: oldNode.activity,
                    state: oldNode.state,
                    transcriptPath: oldNode.transcriptPath,
                    startedAt: oldNode.startedAt,
                    updatedAt: oldNode.updatedAt,
                    finishedAt: oldNode.finishedAt,
                    hiddenInRail: oldNode.hiddenInRail
                )
            }
        }

        if let deadline = hideDeadlinesByID.removeValue(forKey: oldID) {
            hideDeadlinesByID[newID] = min(hideDeadlinesByID[newID] ?? deadline, deadline)
        }

        // Remap any aliases that pointed to `oldID`.
        for (k, v) in aliasToCanonicalID where v == oldID {
            aliasToCanonicalID[k] = newID
        }
    }

    private func resolveAlias(_ id: String) -> String {
        aliasToCanonicalID[id] ?? id
    }

    private func shouldReplaceName(existing: String, with candidate: String, id: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        if existing == id || existing.caseInsensitiveCompare("Subagent") == .orderedSame {
            return true
        }
        return candidate != id && candidate.caseInsensitiveCompare("Subagent") != .orderedSame
    }

    // MARK: - History Pruning

    private func pruneFinishedNodes() {
        let finished = nodes.filter(\.isFinished)
        guard finished.count > maxFinishedNodes else { return }

        let oldestFirst = finished.sorted { ($0.updatedAt, $0.startedAt) < ($1.updatedAt, $1.startedAt) }
        let removedIDs = Set(oldestFirst.prefix(finished.count - maxFinishedNodes).map(\.id))
        nodes.removeAll { removedIDs.contains($0.id) }
        aliasToCanonicalID = aliasToCanonicalID.filter { !removedIDs.contains($0.value) }
        for id in removedIDs {
            hideDeadlinesByID.removeValue(forKey: id)
        }
    }

    // MARK: - Brief Finished Retention in Tab Rail

    private func applyRailVisibility(forNodeAt index: Int, wasFinished: Bool, origin: LogEventOrigin) {
        let node = nodes[index]
        if node.isActive || node.needsAttention {
            nodes[index].hiddenInRail = false
            hideDeadlinesByID.removeValue(forKey: node.id)
            return
        }
        if origin == .initialReplay || finishedRailRetentionSeconds <= 0 {
            nodes[index].hiddenInRail = true
            hideDeadlinesByID.removeValue(forKey: node.id)
            return
        }
        if !wasFinished {
            nodes[index].hiddenInRail = false
            hideDeadlinesByID[node.id] = ContinuousClock.now.advanced(
                by: .seconds(finishedRailRetentionSeconds)
            )
        } else if !node.hiddenInRail, hideDeadlinesByID[node.id] == nil {
            hideDeadlinesByID[node.id] = ContinuousClock.now.advanced(
                by: .seconds(finishedRailRetentionSeconds)
            )
        }
    }

    private func scheduleFinishedHidingIfNeeded() {
        let eligibleIDs = Set(
            nodes
                .filter { $0.isFinished && !$0.needsAttention && !$0.hiddenInRail }
                .map(\.id)
        )
        hideDeadlinesByID = hideDeadlinesByID.filter { eligibleIDs.contains($0.key) }

        guard let nextDeadline = hideDeadlinesByID.values.min() else {
            cancelHideFinished()
            return
        }

        cancelHideFinished()
        hideFinishedTask = Task { [weak self] in
            let remaining = ContinuousClock.now.duration(to: nextDeadline)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
            guard !Task.isCancelled, let self else { return }
            self.hideFinishedTask = nil
            self.expireFinishedRailRetention()
        }
    }

    private func expireFinishedRailRetention() {
        let now = ContinuousClock.now
        let changed = reportingChange {
            for index in nodes.indices {
                let id = nodes[index].id
                guard nodes[index].isFinished,
                      !nodes[index].needsAttention,
                      !nodes[index].hiddenInRail,
                      let deadline = hideDeadlinesByID[id],
                      deadline <= now
                else { continue }
                nodes[index].hiddenInRail = true
                hideDeadlinesByID.removeValue(forKey: id)
            }
        }
        scheduleFinishedHidingIfNeeded()
        if changed {
            onChange?()
        }
    }

    private func cancelHideFinished() {
        hideFinishedTask?.cancel()
        hideFinishedTask = nil
    }

    // MARK: - Automatic Expanding & Collapsing

    private func updateExpansion(origin: LogEventOrigin) {
        guard !nodes.isEmpty else { return }

        if nodes.contains(where: \.isActive) {
            cancelAutoCollapse()
            if pinnedExpansion != false {
                isExpanded = true
            }
            return
        }

        guard isExpanded, pinnedExpansion != true else { return }
        if origin == .initialReplay || autoCollapseDelaySeconds <= 0 {
            cancelAutoCollapse()
            isExpanded = false
        } else if autoCollapseTask == nil {
            autoCollapseTask = Task { [weak self, autoCollapseDelaySeconds] in
                try? await Task.sleep(for: .seconds(autoCollapseDelaySeconds))
                // Anything that should keep the tree open cancels this task.
                guard !Task.isCancelled, let self else { return }
                self.autoCollapseTask = nil
                self.isExpanded = false
                self.onChange?()
            }
        }
    }

    private func cancelAutoCollapse() {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
    }
}

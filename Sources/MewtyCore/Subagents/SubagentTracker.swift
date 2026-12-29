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
    /// How many finished subagents are kept. Active ones are never dropped.
    private let maxFinishedNodes: Int

    private var aliasToCanonicalID: [String: String] = [:]
    /// What the user last chose by hand, which automatic expanding and collapsing respect.
    private var pinnedExpansion: Bool?
    private var autoCollapseTask: Task<Void, Never>?

    public init(
        autoCollapseDelaySeconds: TimeInterval = 2.5,
        maxFinishedNodes: Int = SubagentTracker.defaultMaxFinishedNodes
    ) {
        self.autoCollapseDelaySeconds = autoCollapseDelaySeconds
        self.maxFinishedNodes = max(1, maxFinishedNodes)
    }

    deinit {
        autoCollapseTask?.cancel()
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
            markAllFinished(at: date)
        case let .logFile(id, path, modifiedAt):
            noteLogFile(id: id, path: path, modifiedAt: modifiedAt, origin: origin)
        }
        pruneFinishedNodes()
        updateExpansion(origin: origin)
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
            }
        }
    }

    /// Ends every subagent because the agent running them exited.
    public func finishAll() -> Bool {
        reportingChange {
            apply(.allFinished(Date()), origin: .liveLog)
        }
    }

    /// Forgets every subagent and how the user had the tree expanded.
    @discardableResult
    public func reset() -> Bool {
        reportingChange {
            cancelAutoCollapse()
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
            var existing = nodes[idx]

            if let parentID = update.parentID, !parentID.isEmpty {
                let resolvedParent = resolveAlias(parentID)
                if resolvedParent != canonicalID, existing.parentID != resolvedParent {
                    existing.parentID = resolvedParent
                }
            }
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
        } else {
            let resolvedParent = update.parentID.map { resolveAlias($0) }
            let state = update.change.map(SubagentState.running.applying) ?? .running
            nodes.append(SubagentNode(
                id: canonicalID,
                parentID: resolvedParent == canonicalID ? nil : resolvedParent,
                name: update.name ?? canonicalID,
                task: update.task,
                activity: update.activity,
                state: state,
                transcriptPath: update.transcriptPath,
                startedAt: update.timestamp,
                updatedAt: update.timestamp,
                finishedAt: state.isFinished ? update.timestamp : nil
            ))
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
            nodes[idx].updatedAt = max(nodes[idx].updatedAt, modifiedAt ?? Date())
        }
    }

    /// Whether one of a finished subagent's files was written because it was resumed. Directory
    /// scans also report writes from before it finished and from when it wrapped up.
    private func isResumed(_ node: SubagentNode, fileWrittenAt date: Date, origin: LogEventOrigin) -> Bool {
        guard origin == .liveLog, node.isFinished else { return false }
        return date.timeIntervalSince(node.updatedAt) > Self.finishedWriteGraceSeconds
    }

    private func markAllFinished(at date: Date) {
        for index in nodes.indices where !nodes[index].isFinished {
            nodes[index].state = .done
            nodes[index].updatedAt = max(nodes[index].updatedAt, date)
            nodes[index].finishedAt = max(nodes[index].finishedAt ?? date, date)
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
                if target.parentID == nil, let oldParent = oldNode.parentID, oldParent != newID {
                    target.parentID = oldParent
                }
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

                nodes[existingNewIndex] = target
                nodes.remove(at: oldIndex)
            } else {
                nodes[oldIndex] = SubagentNode(
                    id: newID,
                    parentID: oldNode.parentID == newID ? nil : oldNode.parentID,
                    name: oldNode.name,
                    task: oldNode.task,
                    activity: oldNode.activity,
                    state: oldNode.state,
                    transcriptPath: oldNode.transcriptPath,
                    startedAt: oldNode.startedAt,
                    updatedAt: oldNode.updatedAt,
                    finishedAt: oldNode.finishedAt
                )
            }
        }

        // Remap any child nodes referencing `oldID` as `parentID`.
        for i in nodes.indices where nodes[i].parentID == oldID {
            nodes[i].parentID = (nodes[i].id == newID) ? nil : newID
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

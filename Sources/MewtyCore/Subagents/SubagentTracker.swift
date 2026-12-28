import Dispatch
import Foundation

/// Thread-safe parser context box confined strictly to `SubagentTracker`'s serial `ioQueue`.
private final class ParseStateBox: @unchecked Sendable {
    var state: AdapterParseState

    init(mainTranscriptPath: String) {
        self.state = AdapterParseState(mainTranscriptPath: mainTranscriptPath)
    }
}

/// Fuses Coding Agent Hooks (`SubagentStart` / `SubagentStop` / `SessionEnd`) and
/// zero-polling `kqueue` incremental JSONL streams (`LogTailWatcher` + `DirectoryFileWatcher`)
/// into a stable `Main Agent -> Subagent` tree per terminal tab.
///
/// Key guarantees:
/// - **Single-pass main log tailing**: extracts both `PromptHistoryEntry` and `SubagentUpdate`
///   from ONE `LogTailWatcher` on the main session `.jsonl` (halving fds and I/O).
/// - **Alias coalescing**: merges `tool_use_id` (from main JSONL), `agent_id` (from Hook),
///   and `agent-<id>.meta.json` into a single deduplicated `SubagentNode`.
/// - **Auto-expand / auto-collapse**: expands when active subagents start, auto-collapses
///   when all subagents finish (respecting any manual user toggle via `⌘⇧E` or chevron click).
/// - **Strict fd hygiene**: detaches child watchers when subagents finish and synchronously
///   closes every `O_EVTONLY` fd on `stop()` / tab close / agent exit.
@MainActor
public final class SubagentTracker {
    public private(set) var nodes: [SubagentNode] = []
    public private(set) var isExpanded: Bool = true
    public private(set) var watchedMainTranscriptPath: String?
    public private(set) var watchedAgentKind: AgentKind = .shell

    /// Delay before automatically collapsing the subagent tree once every subagent finishes.
    /// Set to `0` in tests for instant deterministic verification.
    public var autoCollapseDelaySeconds: TimeInterval
    /// Maximum concurrent child subagent JSONL watchers kept open per tab.
    public var maxChildWatchers: Int

    public var onSubagentsChanged: (() -> Void)?
    public var onPromptsDiscovered: (([PromptHistoryEntry]) -> Void)?
    public var onSessionStatusFromLog: ((AgentStatus) -> Void)?

    private let ioQueue = DispatchQueue(label: "dev.mewty.subagent.tracker", qos: .utility)
    private var mainWatcher: LogTailWatcher?
    private var subagentsDirWatcher: DirectoryFileWatcher?
    private var childWatchers: [String: LogTailWatcher] = [:]
    private var childWatcherPathsByID: [String: String] = [:]
    private var aliasToCanonicalID: [String: String] = [:]
    private var hookStoppedIDs: Set<String> = []
    private var activeAdapter: (any AgentLogAdapter)?
    private var autoCollapseTask: Task<Void, Never>?

    private var userPinnedExpanded = false
    private var userPinnedCollapsed = false

    public init(
        autoCollapseDelaySeconds: TimeInterval = 2.5,
        maxChildWatchers: Int = 12
    ) {
        self.autoCollapseDelaySeconds = autoCollapseDelaySeconds
        self.maxChildWatchers = maxChildWatchers
    }

    deinit {
        autoCollapseTask?.cancel()
        mainWatcher?.stop()
        subagentsDirWatcher?.stop()
        for watcher in childWatchers.values {
            watcher.stop()
        }
    }

    public var watchedChildPaths: Set<String> {
        Set(childWatchers.keys)
    }

    public var activeSubagentCount: Int {
        nodes.reduce(into: 0) { count, node in
            if node.isActive { count += 1 }
        }
    }

    public var hasWaitingSubagent: Bool {
        nodes.contains { !$0.isFinished && $0.status == .waitingInput }
    }

    // MARK: - Tree Expansion State

    public func toggleExpanded() {
        setExpanded(!isExpanded, userInitiated: true)
    }

    public func setExpanded(_ expanded: Bool, userInitiated: Bool) {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil

        if userInitiated {
            userPinnedExpanded = expanded
            userPinnedCollapsed = !expanded
        }

        guard isExpanded != expanded else { return }
        isExpanded = expanded
        onSubagentsChanged?()
    }

    // MARK: - Main Transcript & Subagent Directory Watching (kqueue EVFILT_VNODE)

    /// Attaches a single kqueue incremental tailer to the main session JSONL file
    /// and (when applicable, e.g. Claude Code) a kqueue directory watcher for child subagents.
    public func watchMainTranscript(
        path: String,
        agentKind: AgentKind,
        extractPrompts: Bool = true
    ) {
        guard !path.isEmpty else { return }
        let normalizedPath = Self.canonicalPath(path)
        if watchedMainTranscriptPath == normalizedPath, watchedAgentKind == agentKind, mainWatcher != nil {
            return
        }

        stopWatchersOnly()

        watchedMainTranscriptPath = normalizedPath
        watchedAgentKind = agentKind
        let adapter = AgentLogAdapterRegistry.adapter(for: agentKind)
        activeAdapter = adapter

        let stateBox = ParseStateBox(mainTranscriptPath: normalizedPath)
        let watcher = LogTailWatcher(path: normalizedPath, queue: ioQueue) { [weak self] batch in
            var parsedPrompts: [PromptHistoryEntry] = []
            var parsedEvents: [LogStreamEvent] = []

            for line in batch.lines {
                if extractPrompts,
                   let prompt = PromptTranscriptReader.extractPrompt(fromJSONLLine: line, agentKind: agentKind)
                {
                    parsedPrompts.append(prompt)
                }
                if let adapter {
                    let evs = adapter.parseMainTranscriptLine(line, state: &stateBox.state)
                    if !evs.isEmpty {
                        parsedEvents.append(contentsOf: evs)
                    }
                }
            }

            let promptsSnapshot = parsedPrompts
            let eventsSnapshot = parsedEvents
            let isInitial = batch.isInitial
            guard !promptsSnapshot.isEmpty || !eventsSnapshot.isEmpty else { return }

            Task { @MainActor [weak self] in
                guard let self, self.watchedMainTranscriptPath == normalizedPath else { return }
                if !promptsSnapshot.isEmpty {
                    self.onPromptsDiscovered?(promptsSnapshot)
                }
                if !eventsSnapshot.isEmpty {
                    self.applyLogEvents(eventsSnapshot, isInitial: isInitial)
                }
            }
        }
        mainWatcher = watcher
        watcher.start()

        if let adapter,
           let subDir = adapter.subagentsDirectory(forMainTranscriptPath: normalizedPath)
        {
            let dirWatcher = DirectoryFileWatcher(
                directoryPath: subDir,
                queue: ioQueue,
                fileFilter: { fileName in adapter.isRelevantSubagentFile(fileName) }
            ) { [weak self] changeSet in
                var metaEvents: [LogStreamEvent] = []
                var newSubagentFiles: [(id: String, path: String)] = []

                for url in changeSet.addedFiles + changeSet.modifiedFiles {
                    let name = url.lastPathComponent
                    guard let subID = adapter.subagentID(forSubagentFileName: name) else { continue }
                    if adapter.isSubagentMetadataFile(name) {
                        metaEvents.append(contentsOf: adapter.parseSubagentMetadataFile(at: url.path, subagentID: subID))
                    } else if changeSet.addedFiles.contains(url) {
                        newSubagentFiles.append((id: subID, path: url.path))
                    }
                }

                let eventsSnapshot = metaEvents
                let filesSnapshot = newSubagentFiles
                let isInitial = changeSet.isInitial

                Task { @MainActor [weak self] in
                    guard let self, self.watchedMainTranscriptPath == normalizedPath else { return }
                    if !eventsSnapshot.isEmpty {
                        self.applyLogEvents(eventsSnapshot, isInitial: isInitial)
                    }
                    for item in filesSnapshot {
                        self.ensureSubagentEntryAndWatch(
                            id: item.id,
                            transcriptPath: item.path,
                            isInitial: isInitial
                        )
                    }
                }
            }
            subagentsDirWatcher = dirWatcher
            dirWatcher.start()
        }
    }

    // MARK: - Hook Event Fusion (Highest Priority)

    /// Applies a Hook event (`subagent_start`, `subagent_stop`, `session_end`) into the tree.
    /// Returns `true` if `nodes` or `isExpanded` changed.
    @discardableResult
    public func applyHookEvent(_ event: HookEvent, notify: Bool = true) -> Bool {
        let now = Date()
        switch event.event {
        case .subagentStart:
            guard let payload = event.subagent else { return false }
            hookStoppedIDs.remove(payload.id)
            let update = SubagentUpdate(
                id: payload.id,
                parentID: payload.parentID,
                name: payload.name,
                task: payload.task,
                status: payload.state?.agentStatus ?? .running,
                isFinished: false,
                isError: payload.state == .error,
                transcriptPath: payload.transcriptPath,
                timestamp: now
            )
            let changed = applyUpsert(update, fromHook: true, isInitial: false)
            if changed && notify {
                onSubagentsChanged?()
            }
            return changed

        case .subagentStop:
            guard let payload = event.subagent else { return false }
            let targetState = payload.state ?? .done
            let isFinished = (targetState == .done || targetState == .error)
            if isFinished {
                hookStoppedIDs.insert(payload.id)
            }
            let update = SubagentUpdate(
                id: payload.id,
                parentID: payload.parentID,
                name: payload.name,
                task: payload.task,
                status: targetState.agentStatus,
                isFinished: isFinished,
                isError: targetState == .error,
                transcriptPath: payload.transcriptPath,
                timestamp: now
            )
            let changed = applyUpsert(update, fromHook: true, isInitial: false)
            if changed && notify {
                onSubagentsChanged?()
            }
            return changed

        case .sessionEnd:
            return markAllFinishedAndStopWatchers(notify: notify)

        default:
            return false
        }
    }

    // MARK: - Incremental Log Event Fusion

    public func applyLogEvents(_ events: [LogStreamEvent], isInitial: Bool) {
        var changed = false
        var latestSessionStatus: AgentStatus?

        for event in events {
            switch event {
            case let .sessionStatus(status):
                if !isInitial {
                    latestSessionStatus = status
                }
            case let .subagentUpsert(update):
                if applyUpsert(update, fromHook: false, isInitial: isInitial) {
                    changed = true
                }
            case let .subagentMarkAllFinished(date):
                if markAllFinished(at: date, isInitial: isInitial) {
                    changed = true
                }
            }
        }

        if changed {
            onSubagentsChanged?()
        }
        if let latestSessionStatus {
            onSessionStatusFromLog?(latestSessionStatus)
        }
    }

    /// Marks every tracked subagent finished, releases all file/directory watchers immediately,
    /// and collapses completed items if the user didn't pin the tree open.
    @discardableResult
    public func markAllFinishedAndStopWatchers(notify: Bool = true) -> Bool {
        stopWatchersOnly()
        let changed = markAllFinished(at: Date(), isInitial: false)
        if changed && notify {
            onSubagentsChanged?()
        }
        return changed
    }

    /// Stops all `kqueue` watchers and cancels pending timers synchronously (zero leaked fds).
    public func stop() {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
        stopWatchersOnly()
    }

    /// Clears all subagent nodes and stops all watchers (used when resetting a tab to a fresh run).
    public func reset() {
        stop()
        let hadNodes = !nodes.isEmpty
        nodes.removeAll()
        aliasToCanonicalID.removeAll()
        hookStoppedIDs.removeAll()
        userPinnedExpanded = false
        userPinnedCollapsed = false
        isExpanded = true
        if hadNodes {
            onSubagentsChanged?()
        }
    }

    // MARK: - Internal Merging & Coalescing

    @discardableResult
    private func applyUpsert(
        _ update: SubagentUpdate,
        fromHook: Bool,
        isInitial: Bool
    ) -> Bool {
        // Resolve canonical ID through alias map (and promote pending synthetic/tool_use IDs
        // to real canonical agent IDs when aliases or matching active pending nodes arrive).
        let canonicalID = resolveOrCoalesceCanonicalID(for: update, fromHook: fromHook)

        // Never let initial historical JSONL lines reopen a subagent already stopped by a live Hook.
        let blockedByHookStop = !fromHook && isInitial && hookStoppedIDs.contains(canonicalID)

        var changed = false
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
            if let activity = update.activity, !activity.isEmpty {
                existing.activity = activity
            }
            if let path = update.transcriptPath, !path.isEmpty {
                existing.transcriptPath = path
            }

            if !blockedByHookStop {
                if let isFinished = update.isFinished {
                    existing.isFinished = isFinished
                    if isFinished {
                        existing.status = .idle
                    }
                }
                if let nextStatus = update.status {
                    if !existing.isFinished || fromHook || update.isFinished == false {
                        existing.status = nextStatus
                        if nextStatus != .idle {
                            existing.isFinished = false
                        }
                    }
                }
                if update.isError {
                    existing.isError = true
                }
            }

            if existing != nodes[idx] {
                existing.updatedAt = max(existing.updatedAt, update.timestamp)
                nodes[idx] = existing
                changed = true
            }

            syncChildWatcher(for: existing)
        } else {
            let resolvedFinished: Bool
            let resolvedStatus: AgentStatus
            if blockedByHookStop {
                resolvedFinished = true
                resolvedStatus = .idle
            } else if let isFinished = update.isFinished {
                resolvedFinished = isFinished
                resolvedStatus = isFinished ? .idle : (update.status ?? .running)
            } else {
                resolvedStatus = update.status ?? .running
                resolvedFinished = (resolvedStatus == .idle)
            }

            let resolvedParent = update.parentID.map { resolveAlias($0) }
            let node = SubagentNode(
                id: canonicalID,
                parentID: resolvedParent == canonicalID ? nil : resolvedParent,
                name: update.name ?? canonicalID,
                task: update.task,
                activity: update.activity,
                status: resolvedStatus,
                isFinished: resolvedFinished,
                isError: update.isError,
                transcriptPath: update.transcriptPath,
                startedAt: update.timestamp,
                updatedAt: update.timestamp
            )
            nodes.append(node)
            changed = true

            syncChildWatcher(for: node)
        }

        if updateTreeExpansionPolicy(isInitial: isInitial) {
            changed = true
        }
        return changed
    }

    private func resolveOrCoalesceCanonicalID(for update: SubagentUpdate, fromHook: Bool) -> String {
        // 1. If the incoming ID is already registered as an alias of an existing canonical ID, reuse it.
        if let mapped = aliasToCanonicalID[update.id] {
            for alias in update.aliasIDs where alias != mapped {
                aliasToCanonicalID[alias] = mapped
            }
            return mapped
        }

        let canonicalID = update.id

        // 2. If any declared alias currently exists as a node (e.g. `toolu_...` created before
        //    `agentId` was known), promote that node in-place to `canonicalID`.
        for alias in update.aliasIDs where alias != canonicalID {
            aliasToCanonicalID[alias] = canonicalID
            promoteExistingNode(fromOldID: alias, toCanonicalID: canonicalID)
        }

        // 3. Heuristic coalescing when Hook `SubagentStart(agent_id)` arrives right after main JSONL
        //    emitted a `toolu_...` / `agy-sub-...` call without knowing the real agent ID yet.
        if !nodes.contains(where: { $0.id == canonicalID }) {
            if let path = update.transcriptPath,
               let normIncoming = Optional(Self.canonicalPath(path)),
               let byPath = nodes.first(where: { candidate in
                   guard let candidatePath = candidate.transcriptPath else { return false }
                   return Self.canonicalPath(candidatePath) == normIncoming && candidate.id != canonicalID
               })
            {
                aliasToCanonicalID[byPath.id] = canonicalID
                promoteExistingNode(fromOldID: byPath.id, toCanonicalID: canonicalID)
            } else if fromHook,
                      let incomingName = update.name,
                      let pendingIdx = nodes.lastIndex(where: { candidate in
                          isProvisionalID(candidate.id)
                              && candidate.transcriptPath == nil
                              && !candidate.isFinished
                              && candidate.name.caseInsensitiveCompare(incomingName) == .orderedSame
                      })
            {
                let oldID = nodes[pendingIdx].id
                aliasToCanonicalID[oldID] = canonicalID
                promoteExistingNode(fromOldID: oldID, toCanonicalID: canonicalID)
            }
        }

        return canonicalID
    }

    private func promoteExistingNode(fromOldID oldID: String, toCanonicalID newID: String) {
        guard oldID != newID else { return }
        guard let oldIndex = nodes.firstIndex(where: { $0.id == oldID }) else { return }

        if let existingNewIndex = nodes.firstIndex(where: { $0.id == newID }) {
            // Merge older node's metadata into existing canonical node and remove duplicate.
            let oldNode = nodes[oldIndex]
            var target = nodes[existingNewIndex]
            if shouldReplaceName(existing: target.name, with: oldNode.name, id: newID) {
                target.name = oldNode.name
            }
            if target.task == nil { target.task = oldNode.task }
            if target.activity == nil { target.activity = oldNode.activity }
            if target.transcriptPath == nil { target.transcriptPath = oldNode.transcriptPath }
            target.startedAt = min(target.startedAt, oldNode.startedAt)
            nodes[existingNewIndex] = target
            nodes.remove(at: oldIndex)
        } else {
            let old = nodes[oldIndex]
            nodes[oldIndex] = SubagentNode(
                id: newID,
                parentID: old.parentID,
                name: old.name,
                task: old.task,
                activity: old.activity,
                status: old.status,
                isFinished: old.isFinished,
                isError: old.isError,
                transcriptPath: old.transcriptPath,
                startedAt: old.startedAt,
                updatedAt: old.updatedAt
            )
        }

        // Remap any child nodes referencing `oldID` as `parentID`.
        for i in nodes.indices where nodes[i].parentID == oldID {
            nodes[i].parentID = newID
        }
        // Remap any aliases that pointed to `oldID`.
        for (k, v) in aliasToCanonicalID where v == oldID {
            aliasToCanonicalID[k] = newID
        }
        if let watchedPath = childWatcherPathsByID.removeValue(forKey: oldID) {
            childWatcherPathsByID[newID] = watchedPath
        }
    }

    private func resolveAlias(_ id: String) -> String {
        aliasToCanonicalID[id] ?? id
    }

    private func isProvisionalID(_ id: String) -> Bool {
        id.hasPrefix("toolu_") || id.hasPrefix("agy-sub-") || id.hasPrefix("codex-sub-") || id.hasPrefix("pi-sub-")
    }

    private func shouldReplaceName(existing: String, with candidate: String, id: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        if existing == id || existing.caseInsensitiveCompare("Subagent") == .orderedSame {
            return true
        }
        return candidate != id && candidate.caseInsensitiveCompare("Subagent") != .orderedSame
    }

    // MARK: - Child Subagent Log Watching (Bounded, Zero-Polling)

    private func ensureSubagentEntryAndWatch(
        id: String,
        transcriptPath: String,
        isInitial: Bool
    ) {
        let canonicalID = resolveAlias(id)
        if !nodes.contains(where: { $0.id == canonicalID }) {
            let update = SubagentUpdate(
                id: canonicalID,
                name: nil,
                status: isInitial ? nil : .running,
                isFinished: isInitial ? nil : false,
                transcriptPath: transcriptPath,
                timestamp: Date()
            )
            if applyUpsert(update, fromHook: false, isInitial: isInitial) {
                onSubagentsChanged?()
            }
        } else if let existing = nodes.first(where: { $0.id == canonicalID }) {
            syncChildWatcher(for: existing)
        }
    }

    private func syncChildWatcher(for node: SubagentNode) {
        if node.isFinished {
            detachChildWatcher(forSubagentID: node.id, path: node.transcriptPath)
            return
        }
        guard let rawPath = node.transcriptPath, !rawPath.isEmpty else { return }
        let path = Self.canonicalPath(rawPath)
        guard childWatchers[path] == nil else {
            childWatcherPathsByID[node.id] = path
            return
        }
        guard childWatchers.count < maxChildWatchers else { return }
        guard FileManager.default.fileExists(atPath: path) else { return }
        guard let adapter = activeAdapter ?? AgentLogAdapterRegistry.adapter(for: watchedAgentKind) else { return }

        let subID = node.id
        let watcher = LogTailWatcher(path: path, queue: ioQueue) { [weak self] batch in
            var events: [LogStreamEvent] = []
            for line in batch.lines {
                let parsed = adapter.parseSubagentTranscriptLine(line, subagentID: subID, transcriptPath: path)
                if !parsed.isEmpty {
                    events.append(contentsOf: parsed)
                }
            }
            let eventsSnapshot = events
            let isInitial = batch.isInitial
            guard !eventsSnapshot.isEmpty else { return }

            Task { @MainActor [weak self] in
                self?.applyLogEvents(eventsSnapshot, isInitial: isInitial)
            }
        }
        childWatchers[path] = watcher
        childWatcherPathsByID[node.id] = path
        watcher.start()
    }

    private func detachChildWatcher(forSubagentID id: String, path: String?) {
        var candidatePaths: [String] = []
        if let mapped = childWatcherPathsByID.removeValue(forKey: id) {
            candidatePaths.append(mapped)
        }
        if let path, !path.isEmpty {
            let normalized = Self.canonicalPath(path)
            if !candidatePaths.contains(normalized) {
                candidatePaths.append(normalized)
            }
        }
        for candidate in candidatePaths {
            if let watcher = childWatchers.removeValue(forKey: candidate) {
                watcher.stop()
            }
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: - Auto-Expand / Auto-Collapse Policy

    @discardableResult
    private func updateTreeExpansionPolicy(isInitial: Bool) -> Bool {
        guard !nodes.isEmpty else { return false }

        let hasActive = nodes.contains(where: \.isActive)
        if hasActive {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            // Auto-expand when active subagents appear unless the user explicitly collapsed the tree.
            if !isExpanded && !userPinnedCollapsed {
                isExpanded = true
                return true
            }
            return false
        }

        // Every tracked subagent is finished.
        guard !userPinnedExpanded else { return false }

        if isInitial || autoCollapseDelaySeconds <= 0 {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            if isExpanded {
                isExpanded = false
                return true
            }
            return false
        }

        if isExpanded && autoCollapseTask == nil {
            let delayNs = UInt64(autoCollapseDelaySeconds * 1_000_000_000)
            autoCollapseTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self else { return }
                self.autoCollapseTask = nil
                guard !self.nodes.isEmpty,
                      !self.nodes.contains(where: \.isActive),
                      !self.userPinnedExpanded,
                      self.isExpanded
                else { return }
                self.isExpanded = false
                self.onSubagentsChanged?()
            }
        }
        return false
    }

    @discardableResult
    private func markAllFinished(at date: Date, isInitial: Bool) -> Bool {
        var changed = false
        for i in nodes.indices {
            if !nodes[i].isFinished || nodes[i].status != .idle {
                nodes[i].status = .idle
                nodes[i].isFinished = true
                nodes[i].updatedAt = max(nodes[i].updatedAt, date)
                changed = true
            }
            detachChildWatcher(forSubagentID: nodes[i].id, path: nodes[i].transcriptPath)
        }
        if updateTreeExpansionPolicy(isInitial: isInitial) {
            changed = true
        }
        return changed
    }

    private func stopWatchersOnly() {
        watchedMainTranscriptPath = nil
        mainWatcher?.stop()
        mainWatcher = nil
        subagentsDirWatcher?.stop()
        subagentsDirWatcher = nil

        let activeChildren = Array(childWatchers.values)
        childWatchers.removeAll()
        childWatcherPathsByID.removeAll()
        for child in activeChildren {
            child.stop()
        }
    }
}

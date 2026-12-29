import Dispatch
import Foundation

/// Fuses Coding Agent Hooks (`SubagentStart` / `SubagentStop` / `SessionEnd`) and
/// zero-polling `kqueue` incremental JSONL streams (`LogTailWatcher` + `DirectoryFileWatcher`)
/// into a stable `Main Agent -> Subagent` tree per terminal tab.
///
/// Key guarantees:
/// - **Single-pass main log tailing**: extracts both `PromptHistoryEntry` (`.userPrompt`) and
///   `SubagentUpdate` from ONE `JSONSerialization` call per line via `AgentSessionParser`.
/// - **Generation safety**: every asynchronous `@MainActor` delivery checks a monotonic
///   `watchGeneration` token so stale events from prior sessions/resets are always discarded.
/// - **Hook vs Log provenance**: authoritative `.hook` stops cannot be reopened by historical
///   `.initialReplay` or late trailing `.liveLog` events; hook-stop state migrates across aliases.
/// - **Bounded memory & fd hygiene**: caps finished-node history, backfills child watcher slots
///   as subagents finish, and cancels all watchers in parallel on `stop()` / `deinit`.
@MainActor
public final class SubagentTracker {
    /// Provenance of an incoming subagent update used to enforce Hook > Live Log > Replay priority.
    public enum EventOrigin: Equatable, Sendable {
        case hook
        case liveLog
        case initialReplay
    }

    /// Manual vs automatic tree expansion state for the tab rail.
    public enum ExpansionPreference: Equatable, Sendable {
        case automatic
        case pinnedExpanded
        case pinnedCollapsed
    }

    public static let defaultMaxFinishedNodes = 64

    public private(set) var nodes: [SubagentNode] = []
    public private(set) var isExpanded: Bool = true
    public private(set) var expansionPreference: ExpansionPreference = .automatic
    public private(set) var watchedMainTranscriptPath: String?
    public private(set) var watchedAgentKind: AgentKind = .shell
    public private(set) var boundSessionID: String?

    /// Delay before automatically collapsing the subagent tree once every subagent finishes.
    /// Set to `0` in tests for instant deterministic verification.
    public var autoCollapseDelaySeconds: TimeInterval
    /// Maximum concurrent child subagent JSONL watchers kept open per tab.
    public var maxChildWatchers: Int
    /// Maximum number of completed subagent nodes retained in history (active nodes are never pruned).
    public var maxFinishedNodes: Int

    public var onSubagentsChanged: (() -> Void)?
    public var onPromptsDiscovered: (([PromptHistoryEntry]) -> Void)?
    public var onSessionStatusFromLog: ((AgentStatus) -> Void)?
    public var onSessionTitleFromLog: ((String, EventOrigin) -> Void)?

    private let ioQueue = DispatchQueue(label: "dev.mewty.subagent.tracker", qos: .utility)
    private var mainWatcher: LogTailWatcher?
    private var subagentsDirWatcher: DirectoryFileWatcher?
    private var titleMonitor: SessionTitleMonitor?
    private var childWatchers: [String: LogTailWatcher] = [:]
    private var childWatcherPathsByID: [String: String] = [:]
    private var aliasToCanonicalID: [String: String] = [:]
    private var hookStoppedIDs: Set<String> = []
    private var provisionalIDs: Set<String> = []
    private var activeAdapter: (any AgentLogAdapter)?
    private var autoCollapseTask: Task<Void, Never>?
    private var watchGeneration: UInt64 = 0
    private var lastWatchedMainTranscriptPath: String?
    private var watchedExtractPrompts: Bool = true

    public init(
        autoCollapseDelaySeconds: TimeInterval = 2.5,
        maxChildWatchers: Int = 12,
        maxFinishedNodes: Int = SubagentTracker.defaultMaxFinishedNodes
    ) {
        self.autoCollapseDelaySeconds = autoCollapseDelaySeconds
        self.maxChildWatchers = max(1, maxChildWatchers)
        self.maxFinishedNodes = max(1, maxFinishedNodes)
        QueueDispatch.mark(ioQueue)
    }

    deinit {
        autoCollapseTask?.cancel()
        Self.stopWatchersAsync(
            main: mainWatcher,
            dir: subagentsDirWatcher,
            titleMonitor: titleMonitor,
            children: Array(childWatchers.values)
        )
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
            expansionPreference = expanded ? .pinnedExpanded : .pinnedCollapsed
        }

        guard isExpanded != expanded else { return }
        isExpanded = expanded
        onSubagentsChanged?()
    }

    // MARK: - Session Binding & Main Transcript Watching (kqueue EVFILT_VNODE)

    /// Binds the tracker to a specific agent `sessionID`. If already bound to a different
    /// session ID, resets all prior session subagent state before binding the new session
    /// so old session subagents never leak across sessions in the same tab.
    @discardableResult
    public func bindSession(id sessionID: String?, notify: Bool = true) -> Bool {
        let trimmed = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard let normalized else { return false }

        if let existing = boundSessionID, existing != normalized {
            let hadNodes = clearSessionState(stopWatchers: true)
            boundSessionID = normalized
            if hadNodes && notify {
                onSubagentsChanged?()
            }
            return hadNodes
        }
        boundSessionID = normalized
        return false
    }

    /// Attaches a single kqueue incremental tailer to the main session JSONL file
    /// and (when supported by `SubagentDirectoryAdapter`, e.g. Claude Code) a kqueue directory
    /// watcher for child subagents.
    ///
    /// When switching from an existing watched transcript to a different `path`, clears all
    /// prior session subagent state first so subagents from older sessions never leak in.
    public func watchMainTranscript(
        path: String,
        agentKind: AgentKind,
        extractPrompts: Bool = true
    ) {
        guard !path.isEmpty else { return }
        let normalizedPath = PathUtils.canonicalPath(path)
        guard !normalizedPath.isEmpty else { return }
        if watchedMainTranscriptPath == normalizedPath,
           watchedAgentKind == agentKind,
           watchedExtractPrompts == extractPrompts,
           mainWatcher != nil
        {
            return
        }

        let previousPath = watchedMainTranscriptPath ?? lastWatchedMainTranscriptPath
        let switchingTranscript = (previousPath != nil && previousPath != normalizedPath)
        var clearedOldNodes = false

        if switchingTranscript {
            clearedOldNodes = clearSessionState(stopWatchers: true)
        } else {
            stopWatchersOnly(synchronous: false)
        }

        let generation = watchGeneration
        watchedMainTranscriptPath = normalizedPath
        lastWatchedMainTranscriptPath = normalizedPath
        watchedAgentKind = agentKind
        watchedExtractPrompts = extractPrompts
        let adapter = AgentLogAdapterRegistry.adapter(for: agentKind)
        activeAdapter = adapter
        let sessionParser = adapter?.makeSessionParser(mainTranscriptPath: normalizedPath)

        // Attach zero-polling kqueue watcher for sidecar title stores (e.g. Agy SQLite
        // `conversation_summaries.db` + `-wal`, Codex `session_index.jsonl`).
        let titleWatchPaths = adapter?.sessionTitleWatchPaths(forMainTranscriptPath: normalizedPath) ?? []
        let createdTitleMonitor: SessionTitleMonitor?
        if let adapter, !titleWatchPaths.isEmpty {
            let monitor = SessionTitleMonitor(
                paths: titleWatchPaths,
                queue: ioQueue,
                readTitle: {
                    adapter.readSessionTitle(forMainTranscriptPath: normalizedPath)
                },
                onTitle: { [weak self] title, isInitial in
                    let origin: EventOrigin = isInitial ? .initialReplay : .liveLog
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.watchGeneration == generation else { return }
                            self.onSessionTitleFromLog?(title, origin)
                        }
                    }
                }
            )
            titleMonitor = monitor
            monitor.start()
            createdTitleMonitor = monitor
        } else {
            createdTitleMonitor = nil
        }

        let watcher = LogTailWatcher(path: normalizedPath, queue: ioQueue) { [weak self] batch in
            var parsedPrompts: [PromptHistoryEntry] = []
            var parsedEvents: [LogStreamEvent] = []

            if let sessionParser {
                for line in batch.lines {
                    let lineEvents = sessionParser.parseMainTranscriptLine(
                        line,
                        extractPrompts: extractPrompts
                    )
                    for event in lineEvents {
                        if case let .userPrompt(prompt) = event {
                            parsedPrompts.append(prompt)
                        } else {
                            parsedEvents.append(event)
                        }
                    }
                }
            } else if extractPrompts {
                for line in batch.lines {
                    if let prompt = PromptTranscriptReader.extractPrompt(
                        fromJSONLLine: line,
                        agentKind: agentKind
                    ) {
                        parsedPrompts.append(prompt)
                    }
                }
            }

            if !batch.isInitial, !batch.lines.isEmpty {
                createdTitleMonitor?.scheduleRefresh()
            }

            let promptsSnapshot = parsedPrompts
            let eventsSnapshot = parsedEvents
            let origin: EventOrigin = batch.isInitial ? .initialReplay : .liveLog
            guard !promptsSnapshot.isEmpty || !eventsSnapshot.isEmpty else { return }

            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.watchGeneration == generation else { return }
                    if !promptsSnapshot.isEmpty {
                        self.onPromptsDiscovered?(promptsSnapshot)
                    }
                    if !eventsSnapshot.isEmpty {
                        self.applyLogEvents(eventsSnapshot, origin: origin)
                    }
                }
            }
        }
        mainWatcher = watcher
        watcher.start()

        if let dirAdapter = adapter as? any SubagentDirectoryAdapter,
           let subDir = dirAdapter.subagentsDirectory(forMainTranscriptPath: normalizedPath)
        {
            let dirWatcher = DirectoryFileWatcher(
                directoryPath: subDir,
                queue: ioQueue,
                fileFilter: { fileName in dirAdapter.isRelevantSubagentFile(fileName) }
            ) { [weak self] changeSet in
                var metaEvents: [LogStreamEvent] = []
                var newSubagentFiles: [(id: String, path: String)] = []

                for url in changeSet.addedFiles {
                    let name = url.lastPathComponent
                    guard let subID = dirAdapter.subagentID(forSubagentFileName: name) else { continue }
                    if dirAdapter.isSubagentMetadataFile(name) {
                        metaEvents.append(contentsOf: dirAdapter.parseSubagentMetadataFile(at: url.path, subagentID: subID))
                    } else {
                        newSubagentFiles.append((id: subID, path: url.path))
                    }
                }

                for url in changeSet.modifiedFiles {
                    let name = url.lastPathComponent
                    guard let subID = dirAdapter.subagentID(forSubagentFileName: name) else { continue }
                    if dirAdapter.isSubagentMetadataFile(name) {
                        metaEvents.append(contentsOf: dirAdapter.parseSubagentMetadataFile(at: url.path, subagentID: subID))
                    }
                }

                let eventsSnapshot = metaEvents
                let filesSnapshot = newSubagentFiles
                let origin: EventOrigin = changeSet.isInitial ? .initialReplay : .liveLog
                guard !eventsSnapshot.isEmpty || !filesSnapshot.isEmpty else { return }

                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.watchGeneration == generation else { return }
                        var batchChanged = false
                        var latestSessionStatus: AgentStatus?
                        var resultTitle: String?

                        if !eventsSnapshot.isEmpty {
                            let result = self.applyLogEventsWithoutNotifying(eventsSnapshot, origin: origin)
                            if result.changed { batchChanged = true }
                            if let status = result.latestSessionStatus { latestSessionStatus = status }
                            if let title = result.latestSessionTitle { resultTitle = title }
                        }

                        for item in filesSnapshot {
                            if self.ensureSubagentEntryAndWatch(
                                id: item.id,
                                transcriptPath: item.path,
                                origin: origin
                            ) {
                                batchChanged = true
                            }
                        }

                        if batchChanged {
                            self.onSubagentsChanged?()
                        }
                        if let latestSessionStatus {
                            self.onSessionStatusFromLog?(latestSessionStatus)
                        }
                        if let latestSessionTitle = resultTitle {
                            self.onSessionTitleFromLog?(latestSessionTitle, origin)
                        }
                    }
                }
            }
            subagentsDirWatcher = dirWatcher
            dirWatcher.start()
        }

        if clearedOldNodes {
            onSubagentsChanged?()
        }
    }

    // MARK: - Hook Event Fusion (Highest Priority)

    /// Applies a Hook event (`subagent_start`, `subagent_stop`, `session_end`) into the tree.
    /// Returns `true` if `nodes` or `isExpanded` changed.
    @discardableResult
    public func applyHookEvent(_ event: HookEvent, notify: Bool = true) -> Bool {
        let now = Date()
        var sessionResetChanged = false
        if event.event != .sessionEnd, let sid = event.sessionID {
            sessionResetChanged = bindSession(id: sid, notify: false)
        }

        switch event.event {
        case .subagentStart:
            guard let payload = event.subagent else {
                if sessionResetChanged && notify { onSubagentsChanged?() }
                return sessionResetChanged
            }
            let resolvedExisting = resolveAlias(payload.id)
            hookStoppedIDs.remove(payload.id)
            hookStoppedIDs.remove(resolvedExisting)

            let update = SubagentUpdate(
                id: payload.id,
                parentID: payload.parentID,
                name: payload.name,
                task: payload.task,
                status: payload.state?.agentStatus ?? .running,
                isFinished: false,
                isError: payload.state == .error,
                transcriptPath: payload.transcriptPath,
                isProvisional: false,
                timestamp: now
            )
            let changed = applyUpsert(update, origin: .hook, resetErrorOnStart: true) || sessionResetChanged
            if changed && notify {
                onSubagentsChanged?()
            }
            return changed

        case .subagentStop:
            guard let payload = event.subagent else {
                if sessionResetChanged && notify { onSubagentsChanged?() }
                return sessionResetChanged
            }
            let targetState = payload.state ?? .done
            let isFinished = (targetState == .done || targetState == .error)
            if isFinished {
                hookStoppedIDs.insert(payload.id)
                hookStoppedIDs.insert(resolveAlias(payload.id))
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
                isProvisional: false,
                timestamp: now
            )
            let changed = applyUpsert(update, origin: .hook, resetErrorOnStart: false) || sessionResetChanged
            if changed && notify {
                onSubagentsChanged?()
            }
            return changed

        case .sessionEnd:
            boundSessionID = nil
            return markAllFinishedAndStopWatchers(notify: notify)

        default:
            if sessionResetChanged && notify { onSubagentsChanged?() }
            return sessionResetChanged
        }
    }

    // MARK: - Incremental Log Event Fusion

    public func applyLogEvents(_ events: [LogStreamEvent], isInitial: Bool) {
        applyLogEvents(events, origin: isInitial ? .initialReplay : .liveLog)
    }

    public func applyLogEvents(_ events: [LogStreamEvent], origin: EventOrigin) {
        let result = applyLogEventsWithoutNotifying(events, origin: origin)
        if !result.prompts.isEmpty {
            onPromptsDiscovered?(result.prompts)
        }
        if result.changed {
            onSubagentsChanged?()
        }
        if let latestSessionStatus = result.latestSessionStatus {
            onSessionStatusFromLog?(latestSessionStatus)
        }
        if let latestSessionTitle = result.latestSessionTitle {
            onSessionTitleFromLog?(latestSessionTitle, origin)
        }
    }

    /// Marks every tracked subagent finished, releases all file/directory watchers immediately,
    /// and collapses completed items if the user didn't pin the tree open.
    @discardableResult
    public func markAllFinishedAndStopWatchers(notify: Bool = true) -> Bool {
        stopWatchersOnly(synchronous: false)
        let changed = markAllFinished(at: Date(), origin: .liveLog)
        if changed && notify {
            onSubagentsChanged?()
        }
        return changed
    }

    /// Stops all `kqueue` watchers and waits deterministically for underlying fds to close
    /// without deadlocking if invoked from `ioQueue`.
    public func stop() {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
        stopWatchersOnly(synchronous: true)
    }

    /// Stops all `kqueue` watchers asynchronously without blocking `@MainActor` (used for live
    /// settings toggles and runtime pause paths).
    public func stopAsync() {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
        stopWatchersOnly(synchronous: false)
    }

    /// Clears all subagent nodes and stops all watchers (used when resetting a tab to a fresh run).
    public func reset() {
        let hadNodes = clearSessionState(stopWatchers: true)
        lastWatchedMainTranscriptPath = nil
        boundSessionID = nil
        if hadNodes {
            onSubagentsChanged?()
        }
    }

    @discardableResult
    private func clearSessionState(stopWatchers: Bool) -> Bool {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
        if stopWatchers {
            stopWatchersOnly(synchronous: false)
        }
        lastWatchedMainTranscriptPath = nil
        let hadNodes = !nodes.isEmpty
        nodes.removeAll()
        aliasToCanonicalID.removeAll()
        hookStoppedIDs.removeAll()
        provisionalIDs.removeAll()
        expansionPreference = .automatic
        isExpanded = true
        return hadNodes
    }

    // MARK: - Internal Merging & Coalescing

    private func applyLogEventsWithoutNotifying(
        _ events: [LogStreamEvent],
        origin: EventOrigin
    ) -> (changed: Bool, latestSessionStatus: AgentStatus?, latestSessionTitle: String?, prompts: [PromptHistoryEntry]) {
        var changed = false
        var latestSessionStatus: AgentStatus?
        var latestSessionTitle: String?
        var prompts: [PromptHistoryEntry] = []

        for event in events {
            switch event {
            case let .sessionStatus(status):
                if origin != .initialReplay {
                    latestSessionStatus = status
                }
            case let .sessionTitle(title):
                latestSessionTitle = title
            case let .subagentUpsert(update):
                if applyUpsert(update, origin: origin, resetErrorOnStart: false) {
                    changed = true
                }
            case let .subagentMarkAllFinished(date):
                if markAllFinished(at: date, origin: origin) {
                    changed = true
                }
            case let .userPrompt(prompt):
                prompts.append(prompt)
            }
        }

        return (changed, latestSessionStatus, latestSessionTitle, prompts)
    }

    @discardableResult
    private func applyUpsert(
        _ update: SubagentUpdate,
        origin: EventOrigin,
        resetErrorOnStart: Bool
    ) -> Bool {
        let canonicalTranscript = update.transcriptPath
            .map { PathUtils.canonicalPath($0) }
            .flatMap { $0.isEmpty ? nil : $0 }

        let canonicalID = resolveOrCoalesceCanonicalID(
            for: update,
            canonicalTranscriptPath: canonicalTranscript,
            origin: origin
        )

        if update.isProvisional {
            provisionalIDs.insert(canonicalID)
        } else {
            provisionalIDs.remove(canonicalID)
        }

        if origin == .hook && update.isFinished == true {
            hookStoppedIDs.insert(canonicalID)
        }

        // Once stopped by an authoritative Hook, neither historical replay nor late trailing
        // log lines may reopen the subagent.
        let blockedByHookStop = (origin != .hook) && hookStoppedIDs.contains(canonicalID)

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
            if let path = canonicalTranscript {
                existing.transcriptPath = path
            }

            if !blockedByHookStop {
                if resetErrorOnStart {
                    existing.isError = update.isError
                }
                if let isFinished = update.isFinished {
                    existing.isFinished = isFinished
                    if isFinished {
                        existing.status = .idle
                    }
                }
                if let nextStatus = update.status {
                    if !existing.isFinished || origin == .hook || update.isFinished == false {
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
                transcriptPath: canonicalTranscript,
                startedAt: update.timestamp,
                updatedAt: update.timestamp
            )
            nodes.append(node)
            changed = true

            syncChildWatcher(for: node)
        }

        if pruneFinishedNodesIfNeeded() {
            changed = true
        }
        if updateTreeExpansionPolicy(origin: origin) {
            changed = true
        }
        return changed
    }

    private func resolveOrCoalesceCanonicalID(
        for update: SubagentUpdate,
        canonicalTranscriptPath: String?,
        origin: EventOrigin
    ) -> String {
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

        // 3. Coalesce by canonical transcript path (O(N) string compare, zero syscalls) or FIFO
        //    provisional node matching when Hook `SubagentStart` arrives before main JSONL binds ID.
        if !nodes.contains(where: { $0.id == canonicalID }) {
            if let canonicalTranscriptPath,
               let byPath = nodes.first(where: { candidate in
                   candidate.transcriptPath == canonicalTranscriptPath && candidate.id != canonicalID
               })
            {
                aliasToCanonicalID[byPath.id] = canonicalID
                promoteExistingNode(fromOldID: byPath.id, toCanonicalID: canonicalID)
            } else if origin == .hook,
                      let incomingName = update.name,
                      let pendingIdx = nodes.firstIndex(where: { candidate in
                          provisionalIDs.contains(candidate.id)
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

        // Migrate provenance and provisional tracking even if oldID wasn't materialized as a node.
        if hookStoppedIDs.remove(oldID) != nil {
            hookStoppedIDs.insert(newID)
        }
        provisionalIDs.remove(oldID)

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
                target.isError = target.isError || oldNode.isError
                target.startedAt = min(target.startedAt, oldNode.startedAt)

                if hookStoppedIDs.contains(newID) {
                    target.isFinished = true
                    target.status = .idle
                } else if oldNode.updatedAt > target.updatedAt {
                    target.isFinished = oldNode.isFinished
                    target.status = oldNode.status
                }
                target.updatedAt = max(target.updatedAt, oldNode.updatedAt)

                nodes[existingNewIndex] = target
                nodes.remove(at: oldIndex)
            } else {
                nodes[oldIndex] = SubagentNode(
                    id: newID,
                    parentID: oldNode.parentID == newID ? nil : oldNode.parentID,
                    name: oldNode.name,
                    task: oldNode.task,
                    activity: oldNode.activity,
                    status: hookStoppedIDs.contains(newID) ? .idle : oldNode.status,
                    isFinished: hookStoppedIDs.contains(newID) ? true : oldNode.isFinished,
                    isError: oldNode.isError,
                    transcriptPath: oldNode.transcriptPath,
                    startedAt: oldNode.startedAt,
                    updatedAt: oldNode.updatedAt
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
        // Reconcile child watcher mapping without leaking duplicate fds.
        if let oldWatchedPath = childWatcherPathsByID.removeValue(forKey: oldID) {
            if let existingNewPath = childWatcherPathsByID[newID] {
                if existingNewPath != oldWatchedPath,
                   let duplicateWatcher = childWatchers.removeValue(forKey: oldWatchedPath)
                {
                    duplicateWatcher.stopAsync()
                    backfillChildWatchersIfNeeded()
                }
            } else {
                childWatcherPathsByID[newID] = oldWatchedPath
            }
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

    // MARK: - Child Subagent Log Watching (Bounded, Zero-Polling)

    @discardableResult
    private func ensureSubagentEntryAndWatch(
        id: String,
        transcriptPath: String,
        origin: EventOrigin
    ) -> Bool {
        let canonicalID = resolveAlias(id)
        let normalizedPath = PathUtils.canonicalPath(transcriptPath)
        guard !normalizedPath.isEmpty else { return false }

        if let idx = nodes.firstIndex(where: { $0.id == canonicalID }) {
            var changed = false
            if nodes[idx].transcriptPath != normalizedPath {
                nodes[idx].transcriptPath = normalizedPath
                changed = true
            }
            syncChildWatcher(for: nodes[idx])
            return changed
        }

        let isHistoricalOrphan = (origin == .initialReplay)
        let update = SubagentUpdate(
            id: canonicalID,
            name: nil,
            status: isHistoricalOrphan ? .idle : .running,
            isFinished: isHistoricalOrphan,
            transcriptPath: normalizedPath,
            isProvisional: false,
            timestamp: Date()
        )
        return applyUpsert(update, origin: origin, resetErrorOnStart: false)
    }

    private func syncChildWatcher(for node: SubagentNode) {
        if node.isFinished {
            detachChildWatcher(forSubagentID: node.id, path: node.transcriptPath)
            return
        }
        guard let path = node.transcriptPath, !path.isEmpty else { return }
        guard childWatchers[path] == nil else {
            childWatcherPathsByID[node.id] = path
            return
        }
        guard childWatchers.count < maxChildWatchers else { return }
        guard let adapter = activeAdapter ?? AgentLogAdapterRegistry.adapter(for: watchedAgentKind) else { return }

        // Note: `LogTailWatcher` watches the parent directory via kqueue when `path` does not
        // exist yet, so we attach immediately without dropping early before the file appears.
        let subID = node.id
        let generation = watchGeneration
        let watcher = LogTailWatcher(path: path, queue: ioQueue) { [weak self] batch in
            var events: [LogStreamEvent] = []
            for line in batch.lines {
                let parsed = adapter.parseSubagentTranscriptLine(line, subagentID: subID, transcriptPath: path)
                if !parsed.isEmpty {
                    events.append(contentsOf: parsed)
                }
            }
            let eventsSnapshot = events
            let origin: EventOrigin = batch.isInitial ? .initialReplay : .liveLog
            guard !eventsSnapshot.isEmpty else { return }

            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.watchGeneration == generation else { return }
                    self.applyLogEvents(eventsSnapshot, origin: origin)
                }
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
            let normalized = PathUtils.canonicalPath(path)
            if !candidatePaths.contains(normalized) {
                candidatePaths.append(normalized)
            }
        }

        var detachedAny = false
        for candidate in candidatePaths {
            if let watcher = childWatchers.removeValue(forKey: candidate) {
                watcher.stopAsync()
                detachedAny = true
            }
        }
        if detachedAny {
            backfillChildWatchersIfNeeded()
        }
    }

    private func backfillChildWatchersIfNeeded() {
        guard childWatchers.count < maxChildWatchers else { return }
        for node in nodes where !node.isFinished {
            guard childWatchers.count < maxChildWatchers else { break }
            guard let path = node.transcriptPath, !path.isEmpty, childWatchers[path] == nil else {
                continue
            }
            syncChildWatcher(for: node)
        }
    }

    // MARK: - History Pruning

    @discardableResult
    private func pruneFinishedNodesIfNeeded() -> Bool {
        let finishedIndices = nodes.indices.filter { nodes[$0].isFinished }
        guard finishedIndices.count > maxFinishedNodes else { return false }

        let excessCount = finishedIndices.count - maxFinishedNodes
        let sortedOldestFirst = finishedIndices.sorted { lhs, rhs in
            if nodes[lhs].updatedAt != nodes[rhs].updatedAt {
                return nodes[lhs].updatedAt < nodes[rhs].updatedAt
            }
            return nodes[lhs].startedAt < nodes[rhs].startedAt
        }
        let idsToRemove = Set(sortedOldestFirst.prefix(excessCount).map { nodes[$0].id })
        guard !idsToRemove.isEmpty else { return false }

        nodes.removeAll { idsToRemove.contains($0.id) }
        for removedID in idsToRemove {
            hookStoppedIDs.remove(removedID)
            provisionalIDs.remove(removedID)
            if let path = childWatcherPathsByID.removeValue(forKey: removedID),
               let watcher = childWatchers.removeValue(forKey: path)
            {
                watcher.stopAsync()
            }
        }
        aliasToCanonicalID = aliasToCanonicalID.filter { !idsToRemove.contains($0.value) }
        return true
    }

    // MARK: - Auto-Expand / Auto-Collapse Policy

    @discardableResult
    private func updateTreeExpansionPolicy(origin: EventOrigin) -> Bool {
        guard !nodes.isEmpty else { return false }

        let hasActive = nodes.contains(where: \.isActive)
        if hasActive {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            if !isExpanded && expansionPreference != .pinnedCollapsed {
                isExpanded = true
                return true
            }
            return false
        }

        // Every tracked subagent is finished.
        guard expansionPreference != .pinnedExpanded else { return false }

        if origin == .initialReplay || autoCollapseDelaySeconds <= 0 {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            if isExpanded {
                isExpanded = false
                return true
            }
            return false
        }

        if isExpanded && autoCollapseTask == nil {
            let delaySeconds = autoCollapseDelaySeconds
            autoCollapseTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard !Task.isCancelled, let self else { return }
                self.autoCollapseTask = nil
                guard !self.nodes.isEmpty,
                      !self.nodes.contains(where: \.isActive),
                      self.expansionPreference != .pinnedExpanded,
                      self.isExpanded
                else { return }
                self.isExpanded = false
                self.onSubagentsChanged?()
            }
        }
        return false
    }

    @discardableResult
    private func markAllFinished(at date: Date, origin: EventOrigin) -> Bool {
        var changed = false
        for i in nodes.indices {
            if !nodes[i].isFinished || nodes[i].status != .idle {
                nodes[i].status = .idle
                nodes[i].isFinished = true
                nodes[i].updatedAt = max(nodes[i].updatedAt, date)
                changed = true
            }
        }
        let activeChildren = Array(childWatchers.values)
        childWatchers.removeAll()
        childWatcherPathsByID.removeAll()
        Self.stopWatchersAsync(main: nil, dir: nil, titleMonitor: nil, children: activeChildren)

        if pruneFinishedNodesIfNeeded() {
            changed = true
        }
        if updateTreeExpansionPolicy(origin: origin) {
            changed = true
        }
        return changed
    }

    private func stopWatchersOnly(synchronous: Bool) {
        watchGeneration &+= 1
        watchedMainTranscriptPath = nil

        let main = mainWatcher
        mainWatcher = nil
        let dir = subagentsDirWatcher
        subagentsDirWatcher = nil
        let title = titleMonitor
        titleMonitor = nil
        let children = Array(childWatchers.values)
        childWatchers.removeAll()
        childWatcherPathsByID.removeAll()

        if synchronous {
            Self.stopWatchersSynchronously(
                ioQueue: ioQueue,
                main: main,
                dir: dir,
                titleMonitor: title,
                children: children
            )
        } else {
            Self.stopWatchersAsync(main: main, dir: dir, titleMonitor: title, children: children)
        }
    }

    nonisolated private static func stopWatchersAsync(
        main: LogTailWatcher?,
        dir: DirectoryFileWatcher?,
        titleMonitor: SessionTitleMonitor?,
        children: [LogTailWatcher]
    ) {
        main?.stopAsync()
        dir?.stopAsync()
        titleMonitor?.stopAsync()
        for child in children {
            child.stopAsync()
        }
    }

    nonisolated private static func stopWatchersSynchronously(
        ioQueue: DispatchQueue,
        main: LogTailWatcher?,
        dir: DirectoryFileWatcher?,
        titleMonitor: SessionTitleMonitor?,
        children: [LogTailWatcher]
    ) {
        guard main != nil || dir != nil || titleMonitor != nil || !children.isEmpty else { return }

        // Guard against deadlock when teardown is already executing on `ioQueue`.
        if QueueDispatch.isCurrent(ioQueue) {
            stopWatchersAsync(main: main, dir: dir, titleMonitor: titleMonitor, children: children)
            return
        }

        let group = DispatchGroup()
        // Run all stopAsync registrations inline inside ONE QoS-boosted `ioQueue.sync`
        // barrier so libdispatch donates caller QoS (avoiding utility priority inversion).
        let cancelWork = DispatchWorkItem(qos: .userInitiated, flags: .enforceQoS) {
            if let main {
                group.enter()
                main.stopAsync { group.leave() }
            }
            if let dir {
                group.enter()
                dir.stopAsync { group.leave() }
            }
            if let titleMonitor {
                group.enter()
                titleMonitor.stopAsync { group.leave() }
            }
            for child in children {
                group.enter()
                child.stopAsync { group.leave() }
            }
        }
        ioQueue.sync(execute: cancelWork)

        // Donate QoS to drain any queued DispatchSource cancel handlers on `ioQueue`.
        let drainBarrier = DispatchWorkItem(qos: .userInitiated, flags: .enforceQoS) {}
        ioQueue.async(execute: drainBarrier)

        _ = group.wait(timeout: .now() + .milliseconds(250))
    }
}

/// Zero-polling `kqueue` (`EVFILT_VNODE`) watcher for out-of-band agent title stores
/// (such as Agy's `conversation_summaries.db` + `-wal` or Codex's `session_index.jsonl`).
/// Coalesces write bursts on `queue` and closes all descriptors deterministically via `closeGroup`.
private final class SessionTitleMonitor: @unchecked Sendable {
    private static let debounceDelay: DispatchTimeInterval = .milliseconds(180)

    private let paths: [String]
    private let queue: DispatchQueue
    private let readTitle: @Sendable () -> String?
    private let onTitle: @Sendable (String, Bool) -> Void
    private let closeGroup = DispatchGroup()

    private var fileMonitors: [String: VnodeMonitor] = [:]
    private var parentMonitors: [String: VnodeMonitor] = [:]
    private var pendingRefresh: DispatchWorkItem?
    private var lastEmittedTitle: String?
    private var isStopped = false

    init(
        paths: [String],
        queue: DispatchQueue,
        readTitle: @escaping @Sendable () -> String?,
        onTitle: @escaping @Sendable (String, Bool) -> Void
    ) {
        var unique: [String] = []
        for raw in paths {
            let normalized = PathUtils.normalize(raw)
            if !normalized.isEmpty, !unique.contains(normalized) {
                unique.append(normalized)
            }
        }
        self.paths = unique
        self.queue = queue
        self.readTitle = readTitle
        self.onTitle = onTitle
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.reconcileMonitorsOnQueue()
            self.performLookupOnQueue(isInitial: true)
        }
    }

    func scheduleRefresh() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.reconcileMonitorsOnQueue()
            self.scheduleDebouncedLookupOnQueue()
        }
    }

    /// Stops watching synchronously and waits deterministically for all `O_EVTONLY` fds to close.
    /// Safe to invoke from `deinit` without capturing `self` in an escaping closure or deadlocking.
    func stop() {
        let onQueue = QueueDispatch.isCurrent(queue)
        QueueDispatch.sync(on: queue) {
            self.stopOnQueue()
        }
        if !onQueue {
            _ = closeGroup.wait(timeout: .now() + .milliseconds(250))
        }
    }

    func stopAsync(completion: (@Sendable () -> Void)? = nil) {
        let teardown: @Sendable () -> Void = {
            self.stopOnQueue()
            if let completion {
                self.closeGroup.notify(queue: self.queue, execute: completion)
            }
        }

        if QueueDispatch.isCurrent(queue) {
            teardown()
        } else {
            queue.async(execute: teardown)
        }
    }

    private func stopOnQueue() {
        guard !isStopped else { return }
        isStopped = true
        pendingRefresh?.cancel()
        pendingRefresh = nil
        for monitor in fileMonitors.values {
            monitor.cancelOnQueue()
        }
        fileMonitors.removeAll()
        for monitor in parentMonitors.values {
            monitor.cancelOnQueue()
        }
        parentMonitors.removeAll()
    }

    private func reconcileMonitorsOnQueue() {
        guard !isStopped else { return }
        var missingParents = Set<String>()

        for path in paths {
            if let existing = fileMonitors[path] {
                if let currentID = VnodeMonitor.statIdentity(at: path), currentID == existing.identity {
                    continue
                }
                existing.cancelOnQueue()
                fileMonitors.removeValue(forKey: path)
            }

            if let monitor = VnodeMonitor(
                path: path,
                eventMask: [.write, .extend, .attrib, .delete, .rename],
                queue: queue,
                closeGroup: closeGroup,
                onEvent: { [weak self] events in
                    guard let self, !self.isStopped else { return }
                    if events.contains(.delete) || events.contains(.rename) {
                        if let stale = self.fileMonitors.removeValue(forKey: path) {
                            stale.cancelOnQueue()
                        }
                        self.reconcileMonitorsOnQueue()
                    }
                    self.scheduleDebouncedLookupOnQueue()
                }
            ) {
                fileMonitors[path] = monitor
            } else {
                let parent = PathUtils.normalize((path as NSString).deletingLastPathComponent)
                if !parent.isEmpty && parent != path {
                    missingParents.insert(parent)
                }
            }
        }

        // Prune parent watchers whose target files have now appeared.
        for parent in Array(parentMonitors.keys) where !missingParents.contains(parent) {
            parentMonitors.removeValue(forKey: parent)?.cancelOnQueue()
        }

        for parent in missingParents where parentMonitors[parent] == nil {
            if let monitor = VnodeMonitor(
                path: parent,
                eventMask: [.write, .rename],
                queue: queue,
                closeGroup: closeGroup,
                onEvent: { [weak self] _ in
                    guard let self, !self.isStopped else { return }
                    self.reconcileMonitorsOnQueue()
                    self.scheduleDebouncedLookupOnQueue()
                }
            ) {
                parentMonitors[parent] = monitor
            }
        }
    }

    private func scheduleDebouncedLookupOnQueue() {
        guard !isStopped else { return }
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.pendingRefresh = nil
            self.performLookupOnQueue(isInitial: false)
        }
        pendingRefresh = work
        queue.asyncAfter(deadline: .now() + Self.debounceDelay, execute: work)
    }

    private func performLookupOnQueue(isInitial: Bool) {
        guard !isStopped else { return }
        guard let title = readTitle()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty,
              title != lastEmittedTitle
        else { return }
        lastEmittedTitle = title
        onTitle(title, isInitial)
    }
}

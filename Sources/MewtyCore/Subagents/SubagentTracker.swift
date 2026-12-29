import Darwin
import Dispatch
import Foundation

/// Watches zero-polling `kqueue` incremental JSONL streams (`LogTailWatcher` +
/// `DirectoryFileWatcher`) and sidecar metadata stores to maintain a stable
/// `Main Agent -> Subagent` tree per terminal tab without modifying any agent.
///
/// Key guarantees:
/// - **Single-pass main log tailing**: extracts both `PromptHistoryEntry` (`.userPrompt`) and
///   `SubagentUpdate` from ONE `JSONSerialization` call per line via `AgentSessionParser`.
/// - **Generation safety**: every asynchronous `@MainActor` delivery checks a monotonic
///   `watchGeneration` token so stale events from prior sessions/resets are always discarded.
/// - **Bounded memory & fd hygiene**: caps finished-node history, backfills child watcher slots
///   as subagents finish, and cancels all watchers in parallel on `stop()` / `stopAsync()`.
@MainActor
public final class SubagentTracker {
    /// Provenance of an incoming subagent log update.
    public enum EventOrigin: Equatable, Sendable {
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
    /// How long after a subagent finishes its final log lines may still reach disk.
    private static let finishedWriteGraceSeconds: TimeInterval = 2

    public private(set) var nodes: [SubagentNode] = []
    public private(set) var isExpanded: Bool = true
    public private(set) var expansionPreference: ExpansionPreference = .automatic
    public private(set) var watchedMainTranscriptPath: String?
    public private(set) var watchedAgentKind: AgentKind = .shell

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
    private var childWatcherGenerationByPath: [String: UInt64] = [:]
    private var nextChildWatcherGeneration: UInt64 = 0
    private var aliasToCanonicalID: [String: String] = [:]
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

    // MARK: - Main Transcript Watching (kqueue EVFILT_VNODE)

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
        // `conversation_summaries.db` + `-wal`, Codex `session_index.jsonl`) strictly off `@MainActor`.
        let createdTitleMonitor: SessionTitleMonitor?
        if let adapter {
            let monitor = SessionTitleMonitor(
                pathsProvider: {
                    adapter.sessionTitleWatchPaths(forMainTranscriptPath: normalizedPath)
                },
                queue: ioQueue,
                readTitleLookup: {
                    adapter.readSessionTitleLookup(forMainTranscriptPath: normalizedPath)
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
                            parsedEvents.append(Self.canonicalizingPathsOffMainActor(event))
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
                createdTitleMonitor?.scheduleRefreshFromMainStream()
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
                        self.applyLogEvents(eventsSnapshot, origin: origin, pathsAlreadyCanonical: true)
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
                var discoveredSubagentFiles: [(id: String, canonicalPath: String, modDate: Date?, isLiveWrite: Bool)] = []

                func fileModificationDate(_ url: URL) -> Date? {
                    var st = stat()
                    guard Darwin.fstatat(AT_FDCWD, url.path, &st, 0) == 0 else { return nil }
                    return Date(
                        timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                            + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                    )
                }

                for url in changeSet.addedFiles {
                    let name = url.lastPathComponent
                    guard let subID = dirAdapter.subagentID(forSubagentFileName: name) else { continue }
                    if dirAdapter.isSubagentMetadataFile(name) {
                        metaEvents.append(contentsOf: dirAdapter.parseSubagentMetadataFile(at: url.path, subagentID: subID).map(Self.canonicalizingPathsOffMainActor))
                    } else {
                        let canonical = PathUtils.canonicalPath(url.path)
                        if !canonical.isEmpty {
                            discoveredSubagentFiles.append((
                                id: subID,
                                canonicalPath: canonical,
                                modDate: fileModificationDate(url),
                                isLiveWrite: !changeSet.isInitial
                            ))
                        }
                    }
                }

                for url in changeSet.modifiedFiles {
                    let name = url.lastPathComponent
                    guard let subID = dirAdapter.subagentID(forSubagentFileName: name) else { continue }
                    if dirAdapter.isSubagentMetadataFile(name) {
                        metaEvents.append(contentsOf: dirAdapter.parseSubagentMetadataFile(at: url.path, subagentID: subID).map(Self.canonicalizingPathsOffMainActor))
                    } else if !changeSet.isInitial {
                        // A child transcript previously skipped on initial replay received a live write:
                        // wake it up and attach its child tailer immediately.
                        let canonical = PathUtils.canonicalPath(url.path)
                        if !canonical.isEmpty {
                            discoveredSubagentFiles.append((
                                id: subID,
                                canonicalPath: canonical,
                                modDate: fileModificationDate(url),
                                isLiveWrite: true
                            ))
                        }
                    }
                }

                let eventsSnapshot = metaEvents
                let filesSnapshot = discoveredSubagentFiles
                let origin: EventOrigin = changeSet.isInitial ? .initialReplay : .liveLog
                guard !eventsSnapshot.isEmpty || !filesSnapshot.isEmpty else { return }

                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.watchGeneration == generation else { return }
                        var batchChanged = false
                        var latestSessionStatus: AgentStatus?
                        var resultTitle: String?

                        if !eventsSnapshot.isEmpty {
                            let result = self.applyLogEventsWithoutNotifying(
                                eventsSnapshot,
                                origin: origin,
                                pathsAlreadyCanonical: true
                            )
                            if result.changed { batchChanged = true }
                            if let status = result.latestSessionStatus { latestSessionStatus = status }
                            if let title = result.latestSessionTitle { resultTitle = title }
                        }

                        for item in filesSnapshot {
                            if self.ensureSubagentEntryAndWatch(
                                id: item.id,
                                canonicalTranscriptPath: item.canonicalPath,
                                fileModDate: item.modDate,
                                isLiveWrite: item.isLiveWrite,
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

    // MARK: - Incremental Log Event Fusion

    public func applyLogEvents(_ events: [LogStreamEvent], origin: EventOrigin) {
        applyLogEvents(events, origin: origin, pathsAlreadyCanonical: false)
    }

    private func applyLogEvents(
        _ events: [LogStreamEvent],
        origin: EventOrigin,
        pathsAlreadyCanonical: Bool
    ) {
        let result = applyLogEventsWithoutNotifying(
            events,
            origin: origin,
            pathsAlreadyCanonical: pathsAlreadyCanonical
        )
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

    /// Records that the user has seen every current failure. Does not notify observers.
    @discardableResult
    public func acknowledgeErrors() -> Bool {
        var changed = false
        for index in nodes.indices where nodes[index].hasUnseenError {
            nodes[index].isErrorAcknowledged = true
            changed = true
        }
        return changed
    }

    private static func clearError(on node: inout SubagentNode) {
        node.isError = false
        node.isErrorAcknowledged = false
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
        expansionPreference = .automatic
        isExpanded = true
        return hadNodes
    }

    // MARK: - Internal Merging & Coalescing

    private func applyLogEventsWithoutNotifying(
        _ events: [LogStreamEvent],
        origin: EventOrigin,
        pathsAlreadyCanonical: Bool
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
                if applyUpsert(update, origin: origin, pathsAlreadyCanonical: pathsAlreadyCanonical) {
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
        pathsAlreadyCanonical: Bool
    ) -> Bool {
        let canonicalTranscript: String? = update.transcriptPath.flatMap { raw -> String? in
            let path = pathsAlreadyCanonical ? PathUtils.normalize(raw) : PathUtils.canonicalPath(raw)
            return path.isEmpty ? nil : path
        }

        let canonicalID = resolveOrCoalesceCanonicalID(
            for: update,
            canonicalTranscriptPath: canonicalTranscript
        )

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
                // Do not clobber a finished node's final activity with late pre-finish tool progress.
                let isLatePreFinishActivity = existing.isFinished
                    && update.isFinished == nil
                    && update.timestamp < existing.updatedAt
                if !isLatePreFinishActivity {
                    existing.activity = activity
                }
            }
            if let path = canonicalTranscript {
                existing.transcriptPath = path
            }

            if let isFinished = update.isFinished {
                // Guard against an older timestamp reopening an already-finished node during replay.
                let isStaleReopen = existing.isFinished
                    && !isFinished
                    && origin == .initialReplay
                    && update.timestamp < existing.updatedAt
                if !isStaleReopen {
                    if existing.isFinished && !isFinished {
                        Self.clearError(on: &existing)
                    }
                    existing.isFinished = isFinished
                    if isFinished {
                        existing.status = .idle
                    }
                }
            }
            if let nextStatus = update.status {
                if !existing.isFinished || update.isFinished == false {
                    let isStaleReopen = existing.isFinished
                        && origin == .initialReplay
                        && update.timestamp < existing.updatedAt
                    if !isStaleReopen {
                        existing.status = nextStatus
                        if nextStatus != .idle {
                            existing.isFinished = false
                        }
                    }
                }
            }
            if update.isError {
                existing.isError = true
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
            if let isFinished = update.isFinished {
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
        canonicalTranscriptPath: String?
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

        // 3. Coalesce by canonical transcript path (O(N) string compare, zero syscalls).
        if !nodes.contains(where: { $0.id == canonicalID }),
           let canonicalTranscriptPath,
           let byPath = nodes.first(where: { candidate in
               candidate.transcriptPath == canonicalTranscriptPath && candidate.id != canonicalID
           })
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

                if oldNode.updatedAt > target.updatedAt {
                    target.isFinished = oldNode.isFinished
                    target.status = oldNode.status
                }
                if target.isFinished {
                    let hasUnseenError = target.hasUnseenError || oldNode.hasUnseenError
                    target.isError = target.isError || oldNode.isError
                    target.isErrorAcknowledged = target.isError && !hasUnseenError
                } else {
                    Self.clearError(on: &target)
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
                    status: oldNode.status,
                    isFinished: oldNode.isFinished,
                    isError: oldNode.isError,
                    isErrorAcknowledged: oldNode.isErrorAcknowledged,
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
                    childWatcherGenerationByPath.removeValue(forKey: oldWatchedPath)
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
        canonicalTranscriptPath: String,
        fileModDate: Date?,
        isLiveWrite: Bool,
        origin: EventOrigin
    ) -> Bool {
        let canonicalID = resolveAlias(id)
        guard !canonicalTranscriptPath.isEmpty else { return false }

        if let idx = nodes.firstIndex(where: { $0.id == canonicalID }) {
            var changed = false
            if nodes[idx].transcriptPath != canonicalTranscriptPath {
                nodes[idx].transcriptPath = canonicalTranscriptPath
                changed = true
            }
            // If a previously dormant/historical file receives a live write, wake it up so
            // its child tailer attaches and streams the active turn. Directory scans also report
            // writes from before the subagent finished; those must not revive it.
            let isWrittenAfterFinish = fileModDate.map {
                $0.timeIntervalSince(nodes[idx].updatedAt) > Self.finishedWriteGraceSeconds
            } ?? true
            if isLiveWrite,
               isWrittenAfterFinish,
               nodes[idx].isFinished,
               childWatchers[canonicalTranscriptPath] == nil
            {
                Self.clearError(on: &nodes[idx])
                nodes[idx].isFinished = false
                nodes[idx].status = .running
                nodes[idx].updatedAt = max(nodes[idx].updatedAt, fileModDate ?? Date())
                changed = true
                if updateTreeExpansionPolicy(origin: .liveLog) {
                    changed = true
                }
            }
            syncChildWatcher(for: nodes[idx])
            return changed
        }

        let isHistoricalOrphan = (origin == .initialReplay && !isLiveWrite)
        let update = SubagentUpdate(
            id: canonicalID,
            name: nil,
            status: isHistoricalOrphan ? .idle : .running,
            isFinished: isHistoricalOrphan,
            transcriptPath: canonicalTranscriptPath,
            timestamp: fileModDate ?? Date()
        )
        return applyUpsert(update, origin: origin, pathsAlreadyCanonical: true)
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
        nextChildWatcherGeneration &+= 1
        let childGeneration = nextChildWatcherGeneration
        childWatcherGenerationByPath[path] = childGeneration

        let watcher = LogTailWatcher(path: path, queue: ioQueue) { [weak self] batch in
            var events: [LogStreamEvent] = []
            for line in batch.lines {
                let parsed = adapter.parseSubagentTranscriptLine(line, subagentID: subID, transcriptPath: path)
                if !parsed.isEmpty {
                    events.append(contentsOf: parsed.map(Self.canonicalizingPathsOffMainActor))
                }
            }
            let eventsSnapshot = events
            let origin: EventOrigin = batch.isInitial ? .initialReplay : .liveLog
            guard !eventsSnapshot.isEmpty else { return }

            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          self.watchGeneration == generation,
                          self.childWatcherGenerationByPath[path] == childGeneration
                    else { return }
                    self.applyLogEvents(eventsSnapshot, origin: origin, pathsAlreadyCanonical: true)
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
        if let path, !path.isEmpty, !candidatePaths.contains(path) {
            candidatePaths.append(path)
        }

        var detachedAny = false
        for candidate in candidatePaths {
            childWatcherGenerationByPath.removeValue(forKey: candidate)
            if let watcher = childWatchers.removeValue(forKey: candidate) {
                watcher.stopAsync()
                detachedAny = true
            }
        }
        if detachedAny {
            backfillChildWatchersIfNeeded()
        }
    }

    nonisolated private static func canonicalizingPathsOffMainActor(_ event: LogStreamEvent) -> LogStreamEvent {
        guard case let .subagentUpsert(update) = event,
              let rawPath = update.transcriptPath,
              !rawPath.isEmpty
        else {
            return event
        }
        let canonical = PathUtils.canonicalPath(rawPath)
        let normalized = canonical.isEmpty ? nil : canonical
        guard normalized != update.transcriptPath else { return event }
        return .subagentUpsert(SubagentUpdate(
            id: update.id,
            aliasIDs: update.aliasIDs,
            parentID: update.parentID,
            name: update.name,
            task: update.task,
            activity: update.activity,
            status: update.status,
            isFinished: update.isFinished,
            isError: update.isError,
            transcriptPath: normalized,
            timestamp: update.timestamp
        ))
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
            if let path = childWatcherPathsByID.removeValue(forKey: removedID) {
                childWatcherGenerationByPath.removeValue(forKey: path)
                if let watcher = childWatchers.removeValue(forKey: path) {
                    watcher.stopAsync()
                }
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
        childWatcherGenerationByPath.removeAll()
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
        childWatcherGenerationByPath.removeAll()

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
/// Resolves watch paths off `@MainActor`, guards SQLite/index reads with `stat` fingerprints
/// so streaming output never triggers repeated reads, and closes all descriptors via `closeGroup`.
private final class SessionTitleMonitor: @unchecked Sendable {
    private struct FileFingerprint: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private static let debounceDelay: DispatchTimeInterval = .milliseconds(250)
    private static let mainStreamRetryInterval: TimeInterval = 1.5
    private static let maxParentAncestorDepth = 6

    private let pathsProvider: @Sendable () -> [String]
    private let queue: DispatchQueue
    private let readTitleLookup: @Sendable () -> SessionTitleLookup?
    private let onTitle: @Sendable (String, Bool) -> Void
    private let closeGroup = DispatchGroup()

    private var paths: [String] = []
    private var fileMonitors: [String: VnodeMonitor] = [:]
    private var parentMonitors: [String: VnodeMonitor] = [:]
    private var lastFingerprints: [String: FileFingerprint] = [:]
    private var pendingRefresh: DispatchWorkItem?
    private var lastEmittedTitle: String?
    private var lastTitleWasProvisional = false
    private var lastMainStreamNudgeAt: Date = .distantPast
    private var isStopped = false

    init(
        pathsProvider: @escaping @Sendable () -> [String],
        queue: DispatchQueue,
        readTitleLookup: @escaping @Sendable () -> SessionTitleLookup?,
        onTitle: @escaping @Sendable (String, Bool) -> Void
    ) {
        self.pathsProvider = pathsProvider
        self.queue = queue
        self.readTitleLookup = readTitleLookup
        self.onTitle = onTitle
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.refreshPathsOnQueue()
            guard !self.paths.isEmpty else { return }
            self.reconcileMonitorsOnQueue()
            self.lastFingerprints = self.captureFingerprintsOnQueue()
            self.performLookupOnQueue(isInitial: true)
        }
    }

    /// Nudges a throttled title lookup from the main transcript stream while no authoritative
    /// (non-provisional) title has been resolved yet. Once an authoritative title is resolved,
    /// subsequent renames arrive directly from the sidecar `VnodeMonitor` without waking on every
    /// streaming assistant token.
    func scheduleRefreshFromMainStream() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            if self.lastEmittedTitle != nil && !self.lastTitleWasProvisional {
                return
            }
            let now = Date()
            guard now.timeIntervalSince(self.lastMainStreamNudgeAt) >= Self.mainStreamRetryInterval else {
                return
            }
            self.lastMainStreamNudgeAt = now
            self.refreshPathsOnQueue()
            guard !self.paths.isEmpty else { return }
            self.reconcileMonitorsOnQueue()
            let current = self.captureFingerprintsOnQueue()
            if current != self.lastFingerprints || self.lastEmittedTitle == nil || self.lastTitleWasProvisional {
                self.lastFingerprints = current
                self.scheduleDebouncedLookupOnQueue(forceLookup: true)
            }
        }
    }

    private func refreshPathsOnQueue() {
        var unique: [String] = []
        for raw in pathsProvider() {
            let normalized = PathUtils.normalize(raw)
            if !normalized.isEmpty, !unique.contains(normalized) {
                unique.append(normalized)
            }
        }
        if unique != paths {
            let retained = Set(unique)
            for stalePath in Array(fileMonitors.keys) where !retained.contains(stalePath) {
                fileMonitors.removeValue(forKey: stalePath)?.cancelOnQueue()
            }
            paths = unique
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
        var neededParents = Set<String>()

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
                eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
                queue: queue,
                closeGroup: closeGroup,
                onEvent: { [weak self] events in
                    guard let self, !self.isStopped else { return }
                    if events.contains(.delete) || events.contains(.rename) || events.contains(.revoke) {
                        if let stale = self.fileMonitors.removeValue(forKey: path) {
                            stale.cancelOnQueue()
                        }
                        self.refreshPathsOnQueue()
                        self.reconcileMonitorsOnQueue()
                    }
                    self.scheduleDebouncedLookupOnQueue(forceLookup: false)
                }
            ) {
                fileMonitors[path] = monitor
            } else {
                // Attach to the deepest existing ancestor so newly created directories or sidecar
                // databases promote cleanly without polling.
                let ancestors = VnodeMonitor.ancestorCandidates(
                    for: path,
                    maxDepth: Self.maxParentAncestorDepth
                )
                if let existingAncestor = ancestors.first(where: { VnodeMonitor.directoryExists(at: $0.dirPath) }) {
                    neededParents.insert(existingAncestor.dirPath)
                }
            }
        }

        // Also keep a lightweight watch on immediate parent dirs when watching dynamic files
        // like Codex's `state_*.sqlite`, so a newly created database version is discovered immediately.
        for path in paths {
            let parent = PathUtils.normalize((path as NSString).deletingLastPathComponent)
            if !parent.isEmpty && parent != path && VnodeMonitor.directoryExists(at: parent) {
                neededParents.insert(parent)
            }
        }

        for parent in Array(parentMonitors.keys) where !neededParents.contains(parent) {
            parentMonitors.removeValue(forKey: parent)?.cancelOnQueue()
        }

        for parent in neededParents {
            if let existing = parentMonitors[parent] {
                if let currentID = VnodeMonitor.statIdentity(at: parent), currentID == existing.identity {
                    continue
                }
                existing.cancelOnQueue()
                parentMonitors.removeValue(forKey: parent)
            }
            if let monitor = VnodeMonitor(
                path: parent,
                eventMask: [.write, .extend, .link, .rename, .delete, .revoke],
                queue: queue,
                closeGroup: closeGroup,
                onEvent: { [weak self] events in
                    guard let self, !self.isStopped else { return }
                    if events.contains(.delete) || events.contains(.rename) || events.contains(.revoke) {
                        self.parentMonitors.removeValue(forKey: parent)?.cancelOnQueue()
                    }
                    self.refreshPathsOnQueue()
                    self.reconcileMonitorsOnQueue()
                    self.scheduleDebouncedLookupOnQueue(forceLookup: false)
                }
            ) {
                parentMonitors[parent] = monitor
            }
        }

        // Close TOCTOU window: if any previously missing target appeared while attaching parent
        // watches, promote immediately.
        let appeared = paths.contains { fileMonitors[$0] == nil && VnodeMonitor.statIdentity(at: $0) != nil }
        if appeared {
            for path in paths where fileMonitors[path] == nil {
                if let monitor = VnodeMonitor(
                    path: path,
                    eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
                    queue: queue,
                    closeGroup: closeGroup,
                    onEvent: { [weak self] events in
                        guard let self, !self.isStopped else { return }
                        if events.contains(.delete) || events.contains(.rename) || events.contains(.revoke) {
                            self.fileMonitors.removeValue(forKey: path)?.cancelOnQueue()
                            self.refreshPathsOnQueue()
                            self.reconcileMonitorsOnQueue()
                        }
                        self.scheduleDebouncedLookupOnQueue(forceLookup: false)
                    }
                ) {
                    fileMonitors[path] = monitor
                }
            }
        }
    }

    private func scheduleDebouncedLookupOnQueue(forceLookup: Bool) {
        guard !isStopped else { return }
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.pendingRefresh = nil
            let current = self.captureFingerprintsOnQueue()
            if !forceLookup && current == self.lastFingerprints && self.lastEmittedTitle != nil && !self.lastTitleWasProvisional {
                return
            }
            self.lastFingerprints = current
            self.performLookupOnQueue(isInitial: false)
        }
        pendingRefresh = work
        queue.asyncAfter(deadline: .now() + Self.debounceDelay, execute: work)
    }

    private func captureFingerprintsOnQueue() -> [String: FileFingerprint] {
        var result: [String: FileFingerprint] = [:]
        result.reserveCapacity(paths.count)
        for path in paths {
            var st = stat()
            if Darwin.fstatat(AT_FDCWD, path, &st, 0) == 0 {
                result[path] = FileFingerprint(
                    dev: st.st_dev,
                    ino: st.st_ino,
                    size: st.st_size,
                    mtimeSec: st.st_mtimespec.tv_sec,
                    mtimeNsec: st.st_mtimespec.tv_nsec
                )
            }
        }
        return result
    }

    private func performLookupOnQueue(isInitial: Bool) {
        guard !isStopped else { return }
        guard let lookup = readTitleLookup() else { return }
        let title = lookup.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }

        let upgradedFromProvisional = lastTitleWasProvisional && !lookup.isProvisional
        guard title != lastEmittedTitle || upgradedFromProvisional else { return }

        lastEmittedTitle = title
        lastTitleWasProvisional = lookup.isProvisional
        onTitle(title, isInitial)
    }
}

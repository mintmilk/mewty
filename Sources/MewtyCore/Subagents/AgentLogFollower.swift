import Darwin
import Dispatch
import Foundation

/// Something the agent's files said about its background commands or timers.
public enum BackgroundTaskEvent: Equatable, Sendable {
    case updated(BackgroundTaskUpdate)
    case syncActive([BackgroundTaskUpdate], Date)
}

/// What one read of an agent's files reported, sorted by who consumes it.
struct AgentLogBatch: Sendable {
    let origin: LogEventOrigin
    private(set) var prompts: [PromptHistoryEntry] = []
    private(set) var subagentEvents: [SubagentEvent] = []
    private(set) var backgroundTaskEvents: [BackgroundTaskEvent] = []
    private(set) var statuses: [StatusSignal] = []
    private(set) var title: String?

    init(_ events: [LogStreamEvent] = [], origin: LogEventOrigin) {
        self.origin = origin
        add(events)
    }

    var isEmpty: Bool {
        prompts.isEmpty
            && subagentEvents.isEmpty
            && backgroundTaskEvents.isEmpty
            && statuses.isEmpty
            && title == nil
    }

    private mutating func record(_ signal: StatusSignal) {
        if origin == .initialReplay {
            // Replay spans multiple reads. Only the last known turn matters, even across reads.
            let result = StatusSignal.idle(.replayed(completed: signal == .idle(.completed)))
            if statuses.last != result { statuses = [result] }
        } else if statuses.last != signal {
            statuses.append(signal)
        }
    }

    /// Resolves subagent log paths on disk, so call this off the main thread where possible.
    mutating func add(_ events: [LogStreamEvent]) {
        for event in events {
            switch event {
            case let .userPrompt(prompt):
                prompts.append(prompt)
                record(.running)
            case let .sessionStatus(newStatus):
                record(StatusSignal(newStatus))
            case .sessionTurnCancelled:
                record(.idle(.cancelled))
            case .sessionRequestFailed:
                record(.idle(.requestFailed))
            case .sessionStoppedOnError:
                record(.idle(.stoppedOnError))
            case let .sessionTitle(newTitle):
                title = newTitle
            case var .subagentUpsert(update):
                let path = update.transcriptPath.map { PathUtils.canonicalPath($0) }
                update.transcriptPath = path?.isEmpty == false ? path : nil
                subagentEvents.append(.updated(update))
            case let .subagentMarkAllFinished(date):
                subagentEvents.append(.allFinished(date))
            case let .backgroundTaskUpsert(update):
                backgroundTaskEvents.append(.updated(update))
            case let .backgroundTaskSyncActive(tasks, date):
                backgroundTaskEvents.append(.syncActive(tasks, date))
            }
        }
    }

    mutating func add(_ event: SubagentEvent) {
        subagentEvents.append(event)
    }
}

/// Follows the files an agent keeps about one session and passes on what they say: the main
/// transcript, the logs of its subagents, and any separate store of session titles.
///
/// Files are watched with `kqueue`, never polled, and read and parsed on a background queue.
/// Batches arrive on the main actor in order; those from a file that is no longer followed are dropped.
@MainActor
public final class AgentLogFollower {
    /// Identifies who sent a batch, so late ones can be told apart after a file was closed or reopened.
    private typealias SourceID = Int

    private struct SubagentLog {
        let watcher: LogTailWatcher
        let source: SourceID
    }

    public static let defaultMaxSubagentLogs = 12

    /// The main transcript being followed, or `nil` when stopped.
    public private(set) var transcriptPath: String?
    public private(set) var agentKind: AgentKind = .shell

    public var onPrompts: (([PromptHistoryEntry]) -> Void)?
    public var onBackgroundTasks: (([BackgroundTaskEvent], LogEventOrigin) -> Void)?
    public var onStatus: ((StatusSignal) -> Void)?
    public var onTitle: ((String, LogEventOrigin) -> Void)?
    /// Optional transaction wrapper used by `TerminalSession` to coalesce prompts, subagents,
    /// status, and title from a single batch into one alert reconciliation and one change emit.
    var onReceiveBatch: ((LogEventOrigin, () -> Void) -> Void)?

    private let subagents: SubagentTracker
    private let maxSubagentLogs: Int
    private let ioQueue = DispatchQueue(label: "dev.mewty.agent-log-follower", qos: .utility)

    private var adapter: (any AgentLogAdapter)?
    private var mainWatcher: LogTailWatcher?
    private var subagentDirectoryWatcher: DirectoryFileWatcher?
    private var titleMonitor: SessionTitleMonitor?
    private var subagentLogs: [String: SubagentLog] = [:]

    private var lastSource: SourceID = 0
    private var openSources: Set<SourceID> = []
    /// Outlives `stop()`, so that following the same session again keeps its subagents.
    private var lastTranscriptPath: String?

    /// - Parameters:
    ///   - subagents: Receives everything the files say about subagents.
    ///   - maxSubagentLogs: Limits how many subagent logs are open at once.
    public init(subagents: SubagentTracker, maxSubagentLogs: Int = AgentLogFollower.defaultMaxSubagentLogs) {
        self.subagents = subagents
        self.maxSubagentLogs = max(1, maxSubagentLogs)
        QueueDispatch.mark(ioQueue)
    }

    deinit {
        mainWatcher?.stopAsync()
        subagentDirectoryWatcher?.stopAsync()
        titleMonitor?.stopAsync()
        for log in subagentLogs.values {
            log.watcher.stopAsync()
        }
    }

    public var followedSubagentLogPaths: Set<String> {
        Set(subagentLogs.keys)
    }

    // MARK: - Starting & Stopping

    /// Follows the session recorded at `path`. Subagents of a different, earlier session are forgotten.
    ///
    /// - Parameter agentStartedAt: When the agent's process started, if known. Subagents whose log
    ///   was last written before that ended with the process that ran them.
    public func follow(transcriptPath path: String, agentKind: AgentKind, agentStartedAt: Date? = nil) {
        let path = PathUtils.canonicalPath(path)
        guard !path.isEmpty, transcriptPath != path || self.agentKind != agentKind,
              let adapter = AgentLogAdapterRegistry.adapter(for: agentKind)
        else { return }

        stop()
        let isOtherSession = lastTranscriptPath != nil && lastTranscriptPath != path
        let forgotSubagents = isOtherSession && subagents.reset()
        if isOtherSession {
            onBackgroundTasks?([.syncActive([], Date())], .initialReplay)
        }

        transcriptPath = path
        lastTranscriptPath = path
        self.agentKind = agentKind
        self.adapter = adapter

        let deliver = openSource().deliver
        let titleMonitor = makeTitleMonitor(adapter: adapter, transcriptPath: path, deliver: deliver)
        self.titleMonitor = titleMonitor
        titleMonitor.start()

        let parser = adapter.makeSessionParser(mainTranscriptPath: path)
        let mainWatcher = LogTailWatcher(path: path, queue: ioQueue) { lines in
            var batch = AgentLogBatch(origin: lines.origin)
            for line in lines.lines {
                batch.add(parser.parseMainTranscriptLine(line))
            }
            if !lines.isInitial, !lines.lines.isEmpty {
                titleMonitor.scheduleRefreshFromMainStream()
            }
            deliver(batch)
        }
        self.mainWatcher = mainWatcher
        mainWatcher.start()

        if let adapter = adapter as? any SubagentDirectoryAdapter,
           let directory = adapter.subagentsDirectory(forMainTranscriptPath: path)
        {
            let watcher = makeDirectoryWatcher(
                adapter: adapter,
                directory: directory,
                agentStartedAt: agentStartedAt,
                deliver: deliver
            )
            subagentDirectoryWatcher = watcher
            watcher.start()
        }

        if forgotSubagents {
            subagents.onChange?()
        }
    }

    /// Closes every file without waiting. Keeps the subagents found so far.
    public func stop() {
        transcriptPath = nil
        openSources.removeAll()

        mainWatcher?.stopAsync()
        mainWatcher = nil
        subagentDirectoryWatcher?.stopAsync()
        subagentDirectoryWatcher = nil
        titleMonitor?.stopAsync()
        titleMonitor = nil
        for log in subagentLogs.values {
            log.watcher.stopAsync()
        }
        subagentLogs.removeAll()
    }

    /// Stops and forgets the session along with its subagents.
    public func reset() {
        stop()
        lastTranscriptPath = nil
        subagents.reset()
    }

    // MARK: - Delivering

    func receive(_ batch: AgentLogBatch) {
        let apply = {
            if !batch.prompts.isEmpty {
                self.onPrompts?(batch.prompts)
            }
            if !batch.subagentEvents.isEmpty {
                self.subagents.apply(batch.subagentEvents.filter(self.isNews), origin: batch.origin)
                self.syncSubagentLogs()
                if batch.origin == .initialReplay {
                    self.readLogsWrittenSinceFinishing(batch.subagentEvents)
                }
            }
            if !batch.backgroundTaskEvents.isEmpty {
                self.onBackgroundTasks?(batch.backgroundTaskEvents, batch.origin)
            }
            for status in batch.statuses {
                self.onStatus?(status)
            }
            if let title = batch.title {
                self.onTitle?(title, batch.origin)
            }
        }

        if let onReceiveBatch {
            onReceiveBatch(batch.origin, apply)
        } else {
            apply()
        }
    }

    /// When a log was written says something only while it is closed. An open one speaks for itself.
    private func isNews(_ event: SubagentEvent) -> Bool {
        guard case let .logFile(_, path, _) = event else { return true }
        return subagentLogs[path] == nil
    }

    /// Registers a new source and returns the function its batches must go through.
    private func openSource() -> (id: SourceID, deliver: @Sendable (AgentLogBatch) -> Void) {
        lastSource += 1
        let source = lastSource
        openSources.insert(source)
        return (source, { [weak self] batch in
            guard !batch.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.openSources.contains(source) else { return }
                    self.receive(batch)
                }
            }
        })
    }

    // MARK: - Subagent Logs

    /// Follows the logs of active subagents, as many as the limit allows. A log stays open after its
    /// subagent finishes, because that is where it first shows when the subagent goes on, and closes
    /// once an active one needs the place.
    private func syncSubagentLogs() {
        guard transcriptPath != nil, let adapter else { return }
        let knownPaths = Set(subagents.nodes.compactMap(\.transcriptPath))
        for path in subagentLogs.keys where !knownPaths.contains(path) {
            closeSubagentLog(at: path)
        }

        let active = subagents.nodes.filter(\.isActive)
        let activePaths = Set(active.compactMap(\.transcriptPath))
        for node in active {
            guard let path = node.transcriptPath, subagentLogs[path] == nil else { continue }
            if subagentLogs.count >= maxSubagentLogs {
                let finished = subagentLogs.filter { !activePaths.contains($0.key) }
                guard let oldest = finished.min(by: { $0.value.source < $1.value.source }) else { return }
                closeSubagentLog(at: oldest.key)
            }
            openSubagentLog(at: path, of: node, adapter: adapter)
        }
    }

    /// Following may begin while a finished subagent is on a later run, which only its log tells.
    /// Merely reading it changes nothing, so a log written to for another reason does no harm.
    private func readLogsWrittenSinceFinishing(_ events: [SubagentEvent]) {
        guard let adapter else { return }
        for case let .logFile(_, path, modifiedAt?) in events where subagentLogs[path] == nil {
            guard subagentLogs.count < maxSubagentLogs else { return }
            if let node = subagents.nodes.first(where: { $0.transcriptPath == path }),
               node.isFinished, let finishedAt = node.finishedAt, modifiedAt > finishedAt
            {
                openSubagentLog(at: path, of: node, adapter: adapter)
            }
        }
    }

    private func openSubagentLog(at path: String, of node: SubagentNode, adapter: any AgentLogAdapter) {
        let (source, deliver) = openSource()
        let parseLine = adapter.makeSubagentLineParser(subagentID: node.id, transcriptPath: path)
        // The file may not exist yet; the watcher waits for it to appear.
        let watcher = LogTailWatcher(path: path, queue: ioQueue) { lines in
            var batch = AgentLogBatch(origin: lines.origin)
            for line in lines.lines {
                batch.add(parseLine(line))
            }
            deliver(batch)
        }
        subagentLogs[path] = SubagentLog(watcher: watcher, source: source)
        watcher.start()
    }

    private func closeSubagentLog(at path: String) {
        guard let log = subagentLogs.removeValue(forKey: path) else { return }
        openSources.remove(log.source)
        log.watcher.stopAsync()
    }

    private func makeDirectoryWatcher(
        adapter: any SubagentDirectoryAdapter,
        directory: String,
        agentStartedAt: Date?,
        deliver: @escaping @Sendable (AgentLogBatch) -> Void
    ) -> DirectoryFileWatcher {
        DirectoryFileWatcher(
            directoryPath: directory,
            queue: ioQueue,
            fileFilter: { adapter.isRelevantSubagentFile($0) }
        ) { changes in
            var batch = AgentLogBatch(origin: changes.isInitial ? .initialReplay : .liveLog)
            var logFiles: [SubagentEvent] = []
            for url in changes.addedFiles + changes.modifiedFiles {
                let name = url.lastPathComponent
                guard let id = adapter.subagentID(forSubagentFileName: name) else { continue }
                if adapter.isSubagentMetadataFile(name) {
                    batch.add(adapter.parseSubagentMetadataFile(at: url.path, subagentID: id))
                } else {
                    let path = PathUtils.canonicalPath(url.path)
                    guard !path.isEmpty else { continue }
                    let modifiedAt = Self.modificationDate(of: url)
                    if changes.isInitial, let modifiedAt, let agentStartedAt, modifiedAt < agentStartedAt {
                        logFiles.append(.updated(.finished(id: id, transcriptPath: path, timestamp: modifiedAt)))
                    } else {
                        logFiles.append(.logFile(id: id, path: path, modifiedAt: modifiedAt))
                    }
                }
            }
            // Metadata says which subagent a log belongs to, so it goes first.
            for logFile in logFiles {
                batch.add(logFile)
            }
            deliver(batch)
        }
    }

    nonisolated private static func modificationDate(of url: URL) -> Date? {
        var info = stat()
        guard Darwin.fstatat(AT_FDCWD, url.path, &info, 0) == 0 else { return nil }
        let modified = info.st_mtimespec
        return Date(timeIntervalSince1970: TimeInterval(modified.tv_sec) + TimeInterval(modified.tv_nsec) / 1e9)
    }

    // MARK: - Titles

    private func makeTitleMonitor(
        adapter: any AgentLogAdapter,
        transcriptPath: String,
        deliver: @escaping @Sendable (AgentLogBatch) -> Void
    ) -> SessionTitleMonitor {
        SessionTitleMonitor(
            transcriptPath: transcriptPath,
            pathsProvider: { adapter.sessionTitleWatchPaths(forMainTranscriptPath: transcriptPath) },
            batchReadLookups: { adapter.readSessionTitleLookups(forMainTranscriptPaths: $0) },
            onTitle: { title, isInitial in
                deliver(AgentLogBatch([.sessionTitle(title)], origin: isInitial ? .initialReplay : .liveLog))
            }
        )
    }
}

private extension LogTailBatch {
    var origin: LogEventOrigin {
        isInitial ? .initialReplay : .liveLog
    }
}

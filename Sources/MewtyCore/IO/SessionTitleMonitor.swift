import Darwin
import Dispatch
import Foundation

/// Zero-polling `kqueue` (`EVFILT_VNODE`) watcher for out-of-band agent title stores
/// (such as Agy's shared `conversation_summaries.db` + `-wal`).
///
/// Tabs watching the same backing store share a single `VnodeMonitor` group and a single debounced
/// batched SQLite query (`WHERE conversation_id IN (...)`) instead of multiplying file descriptors
/// and database connections by the number of open tabs. All descriptors close deterministically
/// when the last subscriber for a store stops.
final class SessionTitleMonitor: @unchecked Sendable {
    private let subscriberID = UUID()
    private let transcriptPath: String
    private let pathsProvider: @Sendable () -> [String]
    private let batchReadLookups: @Sendable ([String]) -> [String: SessionTitleLookup]
    private let onTitle: @Sendable (String, Bool) -> Void
    private let hub: SharedTitleWatchHub

    init(
        transcriptPath: String,
        pathsProvider: @escaping @Sendable () -> [String],
        batchReadLookups: @escaping @Sendable ([String]) -> [String: SessionTitleLookup],
        onTitle: @escaping @Sendable (String, Bool) -> Void,
        hub: SharedTitleWatchHub = .shared
    ) {
        self.transcriptPath = transcriptPath
        self.pathsProvider = pathsProvider
        self.batchReadLookups = batchReadLookups
        self.onTitle = onTitle
        self.hub = hub
    }

    convenience init(
        pathsProvider: @escaping @Sendable () -> [String],
        queue _: DispatchQueue,
        readTitleLookup: @escaping @Sendable () -> SessionTitleLookup?,
        onTitle: @escaping @Sendable (String, Bool) -> Void
    ) {
        let syntheticPath = UUID().uuidString
        self.init(
            transcriptPath: syntheticPath,
            pathsProvider: pathsProvider,
            batchReadLookups: { paths in
                guard paths.contains(syntheticPath), let lookup = readTitleLookup() else { return [:] }
                return [syntheticPath: lookup]
            },
            onTitle: onTitle
        )
    }

    deinit {
        stop()
    }

    func start() {
        hub.start(
            subscriberID: subscriberID,
            transcriptPath: transcriptPath,
            pathsProvider: pathsProvider,
            batchReadLookups: batchReadLookups,
            onTitle: onTitle
        )
    }

    /// Nudges a throttled title lookup from the main transcript stream while no authoritative
    /// (non-provisional) title has been resolved yet. Once an authoritative title is resolved,
    /// subsequent renames arrive directly from the shared sidecar `VnodeMonitor`.
    func scheduleRefreshFromMainStream() {
        hub.scheduleRefreshFromMainStream(subscriberID: subscriberID)
    }

    func stop() {
        hub.stop(subscriberID: subscriberID, waitForClose: true)
    }

    func stopAsync() {
        hub.stop(subscriberID: subscriberID, waitForClose: false)
    }
}

/// Process-wide coordinator sharing `VnodeMonitor` descriptors and batched read-only lookups
/// across all `SessionTitleMonitor` instances pointing at the same title store paths.
final class SharedTitleWatchHub: @unchecked Sendable {
    static let shared = SharedTitleWatchHub()

    private struct FileFingerprint: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct WatchKey: Hashable {
        let paths: [String]
    }

    private struct Subscriber {
        let id: UUID
        let transcriptPath: String
        let onTitle: @Sendable (String, Bool) -> Void
        var lastEmittedTitle: String?
        var lastTitleWasProvisional = false
        var lastMainStreamNudgeAt: Date = .distantPast
    }

    private final class WatchGroup {
        let id = UUID()
        let key: WatchKey
        let batchReadLookups: @Sendable ([String]) -> [String: SessionTitleLookup]
        let closeGroup = DispatchGroup()

        var subscribers: [UUID: Subscriber] = [:]
        var fileMonitors: [String: VnodeMonitor] = [:]
        var parentMonitors: [String: VnodeMonitor] = [:]
        var lastFingerprints: [String: FileFingerprint] = [:]
        var pendingRefresh: DispatchWorkItem?

        init(
            key: WatchKey,
            batchReadLookups: @escaping @Sendable ([String]) -> [String: SessionTitleLookup]
        ) {
            self.key = key
            self.batchReadLookups = batchReadLookups
        }

        func teardownMonitors() {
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
    }

    private static let debounceDelay: DispatchTimeInterval = .milliseconds(250)
    private static let mainStreamRetryInterval: TimeInterval = 1.5
    private static let maxParentAncestorDepth = 6
    private static var fileEventMask: DispatchSource.FileSystemEvent {
        [.write, .extend, .attrib, .delete, .rename, .revoke]
    }

    private let queue: DispatchQueue
    private var groups: [WatchKey: WatchGroup] = [:]
    private var keyBySubscriber: [UUID: WatchKey] = [:]
    private var stoppedSubscribers: Set<UUID> = []

    init(label: String = "dev.mewty.session-title-hub") {
        let q = DispatchQueue(label: label, qos: .utility)
        QueueDispatch.mark(q)
        self.queue = q
    }

    /// Number of currently active shared watch groups (for diagnostics & unit tests).
    var activeWatchGroupCount: Int {
        QueueDispatch.sync(on: queue) { groups.count }
    }

    func start(
        subscriberID: UUID,
        transcriptPath: String,
        pathsProvider: @escaping @Sendable () -> [String],
        batchReadLookups: @escaping @Sendable ([String]) -> [String: SessionTitleLookup],
        onTitle: @escaping @Sendable (String, Bool) -> Void
    ) {
        queue.async { [self] in
            guard !stoppedSubscribers.contains(subscriberID) else { return }
            let paths = normalizedUniquePaths(pathsProvider())
            guard !paths.isEmpty else { return }

            let key = WatchKey(paths: paths)
            let group: WatchGroup
            if let existing = groups[key] {
                group = existing
            } else {
                group = WatchGroup(key: key, batchReadLookups: batchReadLookups)
                groups[key] = group
                reconcileMonitorsOnQueue(for: group)
                group.lastFingerprints = captureFingerprintsOnQueue(for: paths)
            }

            let subscriber = Subscriber(
                id: subscriberID,
                transcriptPath: transcriptPath,
                onTitle: onTitle
            )
            group.subscribers[subscriberID] = subscriber
            keyBySubscriber[subscriberID] = key

            // Perform initial lookup for just this newly attached subscriber.
            let lookups = group.batchReadLookups([transcriptPath])
            if let lookup = lookups[transcriptPath] {
                deliverLookupOnQueue(lookup, to: subscriberID, in: group, isInitial: true)
            }
        }
    }

    func scheduleRefreshFromMainStream(subscriberID: UUID) {
        queue.async { [self] in
            guard let key = keyBySubscriber[subscriberID],
                  let group = groups[key],
                  var subscriber = group.subscribers[subscriberID]
            else { return }

            if subscriber.lastEmittedTitle != nil && !subscriber.lastTitleWasProvisional {
                return
            }
            let now = Date()
            guard now.timeIntervalSince(subscriber.lastMainStreamNudgeAt) >= Self.mainStreamRetryInterval else {
                return
            }
            subscriber.lastMainStreamNudgeAt = now
            group.subscribers[subscriberID] = subscriber

            reconcileMonitorsOnQueue(for: group)
            let current = captureFingerprintsOnQueue(for: group.key.paths)
            if current != group.lastFingerprints || subscriber.lastEmittedTitle == nil || subscriber.lastTitleWasProvisional {
                group.lastFingerprints = current
                scheduleDebouncedLookupOnQueue(for: group, forceLookup: true)
            }
        }
    }

    func stop(subscriberID: UUID, waitForClose: Bool) {
        if waitForClose {
            let onQueue = QueueDispatch.isCurrent(queue)
            let closedGroup: DispatchGroup? = QueueDispatch.sync(on: queue) {
                self.removeSubscriberOnQueue(subscriberID)
            }
            if !onQueue, let closedGroup {
                _ = closedGroup.wait(timeout: .now() + .milliseconds(250))
            }
        } else {
            let work: @Sendable () -> Void = {
                _ = self.removeSubscriberOnQueue(subscriberID)
            }
            if QueueDispatch.isCurrent(queue) {
                work()
            } else {
                queue.async(execute: work)
            }
        }
    }

    // MARK: - Queue-Confined Internals

    private func removeSubscriberOnQueue(_ subscriberID: UUID) -> DispatchGroup? {
        stoppedSubscribers.insert(subscriberID)
        // Bound tombstones so long-lived sessions never accumulate IDs.
        if stoppedSubscribers.count > 2048 {
            stoppedSubscribers.removeAll(keepingCapacity: false)
            stoppedSubscribers.insert(subscriberID)
        }

        guard let key = keyBySubscriber.removeValue(forKey: subscriberID),
              let group = groups[key]
        else { return nil }

        group.subscribers.removeValue(forKey: subscriberID)
        guard group.subscribers.isEmpty else { return nil }

        group.teardownMonitors()
        groups.removeValue(forKey: key)
        return group.closeGroup
    }

    private func normalizedUniquePaths(_ rawPaths: [String]) -> [String] {
        var unique: [String] = []
        for raw in rawPaths {
            let normalized = PathUtils.normalize(raw)
            if !normalized.isEmpty, !unique.contains(normalized) {
                unique.append(normalized)
            }
        }
        return unique
    }

    private func attachTargetMonitorOnQueue(for path: String, in group: WatchGroup) -> Bool {
        let key = group.key
        let groupID = group.id
        var existing = group.fileMonitors[path]
        let ok = VnodeMonitor.reuseOrAttach(
            existing: &existing,
            path: path,
            eventMask: Self.fileEventMask,
            queue: queue,
            closeGroup: group.closeGroup,
            onEvent: { [weak self] events in
                guard let self, let group = self.groups[key], group.id == groupID else { return }
                if events.contains(.delete) || events.contains(.rename) || events.contains(.revoke) {
                    group.fileMonitors.removeValue(forKey: path)?.cancelOnQueue()
                    self.reconcileMonitorsOnQueue(for: group)
                }
                self.scheduleDebouncedLookupOnQueue(for: group, forceLookup: false)
            }
        )
        group.fileMonitors[path] = existing
        return ok
    }

    private func reconcileMonitorsOnQueue(for group: WatchGroup) {
        guard groups[group.key] === group else { return }
        var neededParents = Set<String>()

        for path in group.key.paths {
            if !attachTargetMonitorOnQueue(for: path, in: group) {
                let ancestors = VnodeMonitor.ancestorCandidates(
                    for: path,
                    maxDepth: Self.maxParentAncestorDepth
                )
                if let existingAncestor = ancestors.first(where: { VnodeMonitor.directoryExists(at: $0.dirPath) }) {
                    neededParents.insert(existingAncestor.dirPath)
                }
            }
        }

        for parent in Array(group.parentMonitors.keys) where !neededParents.contains(parent) {
            group.parentMonitors.removeValue(forKey: parent)?.cancelOnQueue()
        }

        let key = group.key
        let groupID = group.id
        for parent in neededParents {
            var existing = group.parentMonitors[parent]
            _ = VnodeMonitor.reuseOrAttach(
                existing: &existing,
                path: parent,
                eventMask: VnodeMonitor.directoryEventMask,
                queue: queue,
                closeGroup: group.closeGroup,
                onEvent: { [weak self] events in
                    guard let self, let group = self.groups[key], group.id == groupID else { return }
                    if events.contains(.delete) || events.contains(.rename) || events.contains(.revoke) {
                        group.parentMonitors.removeValue(forKey: parent)?.cancelOnQueue()
                    }
                    self.reconcileMonitorsOnQueue(for: group)
                    self.scheduleDebouncedLookupOnQueue(for: group, forceLookup: false)
                }
            )
            group.parentMonitors[parent] = existing
        }

        for path in group.key.paths where group.fileMonitors[path] == nil && VnodeMonitor.statIdentity(at: path) != nil {
            _ = attachTargetMonitorOnQueue(for: path, in: group)
        }
    }

    private func scheduleDebouncedLookupOnQueue(for group: WatchGroup, forceLookup: Bool) {
        guard groups[group.key] === group else { return }
        let key = group.key
        let groupID = group.id
        group.pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let group = self.groups[key], group.id == groupID else { return }
            group.pendingRefresh = nil

            let current = self.captureFingerprintsOnQueue(for: group.key.paths)
            let anyNeedsTitle = group.subscribers.values.contains {
                $0.lastEmittedTitle == nil || $0.lastTitleWasProvisional
            }
            if !forceLookup && current == group.lastFingerprints && !anyNeedsTitle {
                return
            }
            group.lastFingerprints = current
            self.performBatchLookupOnQueue(for: group)
        }
        group.pendingRefresh = work
        queue.asyncAfter(deadline: .now() + Self.debounceDelay, execute: work)
    }

    private func captureFingerprintsOnQueue(for paths: [String]) -> [String: FileFingerprint] {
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

    private func performBatchLookupOnQueue(for group: WatchGroup) {
        guard !group.subscribers.isEmpty else { return }
        var uniquePaths: [String] = []
        var seen = Set<String>()
        for sub in group.subscribers.values {
            if seen.insert(sub.transcriptPath).inserted {
                uniquePaths.append(sub.transcriptPath)
            }
        }
        let lookups = group.batchReadLookups(uniquePaths)
        for (id, sub) in group.subscribers {
            if let lookup = lookups[sub.transcriptPath] {
                deliverLookupOnQueue(lookup, to: id, in: group, isInitial: false)
            }
        }
    }

    private func deliverLookupOnQueue(
        _ lookup: SessionTitleLookup,
        to subscriberID: UUID,
        in group: WatchGroup,
        isInitial: Bool
    ) {
        guard var subscriber = group.subscribers[subscriberID] else { return }
        let title = lookup.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }

        let upgradedFromProvisional = subscriber.lastTitleWasProvisional && !lookup.isProvisional
        guard title != subscriber.lastEmittedTitle || upgradedFromProvisional else { return }

        subscriber.lastEmittedTitle = title
        subscriber.lastTitleWasProvisional = lookup.isProvisional
        group.subscribers[subscriberID] = subscriber
        subscriber.onTitle(title, isInitial)
    }
}

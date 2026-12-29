import Darwin
import Dispatch
import Foundation

/// Zero-polling `kqueue` (`EVFILT_VNODE`) watcher for out-of-band agent title stores
/// (such as Agy's `conversation_summaries.db` + `-wal` or Codex's `session_index.jsonl`).
/// Resolves watch paths off `@MainActor`, guards SQLite/index reads with `stat` fingerprints
/// so streaming output never triggers repeated reads, and closes all descriptors via `closeGroup`.
final class SessionTitleMonitor: @unchecked Sendable {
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

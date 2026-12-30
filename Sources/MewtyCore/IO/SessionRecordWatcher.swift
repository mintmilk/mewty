import Darwin
import Dispatch
import Foundation

/// Zero-polling `kqueue` (`EVFILT_VNODE`) watcher for a single agent session-record file
/// (such as Claude Code's `~/.claude/sessions/<pid>.json`).
///
/// Wakes only when the record file is created, modified, atomically replaced, or removed so
/// same-PID `/clear` and `/resume` transitions are detected immediately without running repeated
/// `libproc` retries on every Return keypress.
final class SessionRecordWatcher: @unchecked Sendable {
    private static let debounceDelay: DispatchTimeInterval = .milliseconds(80)
    private static let maxParentAncestorDepth = 4

    private let queue: DispatchQueue
    private let onChange: @Sendable () -> Void
    private let closeGroup = DispatchGroup()

    private var watchedPath: String?
    private var fileMonitor: VnodeMonitor?
    private var parentMonitor: VnodeMonitor?
    private var pendingNotify: DispatchWorkItem?
    private var stopped = false

    init(queue: DispatchQueue? = nil, onChange: @escaping @Sendable () -> Void) {
        let resolvedQueue = queue ?? DispatchQueue(
            label: "dev.mewty.session-record-watcher.\(UUID().uuidString.prefix(8))",
            qos: .utility
        )
        QueueDispatch.mark(resolvedQueue)
        self.queue = resolvedQueue
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    /// Starts (or re-targets) watching `path`. Calling with the already-watched canonical path is a no-op.
    func watch(path rawPath: String) {
        let normalized = PathUtils.normalize(rawPath)
        guard !normalized.isEmpty else {
            stopAsync()
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            if !self.stopped && self.watchedPath == normalized && (self.fileMonitor != nil || self.parentMonitor != nil) {
                return
            }
            self.stopped = false
            self.teardownMonitorsOnQueue()
            self.watchedPath = normalized
            self.attachOnQueue()
        }
    }

    func stop() {
        let onQueue = QueueDispatch.isCurrent(queue)
        QueueDispatch.sync(on: queue) {
            self.stopOnQueue()
        }
        if !onQueue {
            _ = closeGroup.wait(timeout: .now() + .milliseconds(250))
        }
    }

    func stopAsync() {
        let teardown: @Sendable () -> Void = {
            self.stopOnQueue()
        }
        if QueueDispatch.isCurrent(queue) {
            teardown()
        } else {
            queue.async(execute: teardown)
        }
    }

    private func stopOnQueue() {
        stopped = true
        watchedPath = nil
        teardownMonitorsOnQueue()
    }

    private func teardownMonitorsOnQueue() {
        pendingNotify?.cancel()
        pendingNotify = nil
        fileMonitor?.cancelOnQueue()
        fileMonitor = nil
        parentMonitor?.cancelOnQueue()
        parentMonitor = nil
    }

    private static var fileEventMask: DispatchSource.FileSystemEvent {
        [.write, .extend, .attrib, .delete, .rename, .revoke]
    }

    private func attachOnQueue() {
        guard !stopped, let path = watchedPath else { return }

        let attachedFile = VnodeMonitor.reuseOrAttach(
            existing: &fileMonitor,
            path: path,
            eventMask: Self.fileEventMask,
            queue: queue,
            closeGroup: closeGroup,
            onEvent: { [weak self] flags in
                guard let self, !self.stopped else { return }
                if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                    self.fileMonitor?.cancelOnQueue()
                    self.fileMonitor = nil
                    self.attachOnQueue()
                }
                self.scheduleNotifyOnQueue()
            }
        )

        // Watch the parent directory (or deepest existing ancestor) when the file does not exist
        // yet or may be atomically replaced via rename.
        let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let watchDir: String?
        if VnodeMonitor.directoryExists(at: parentPath) {
            watchDir = parentPath
        } else {
            watchDir = VnodeMonitor.ancestorCandidates(for: path, maxDepth: Self.maxParentAncestorDepth)
                .first(where: { VnodeMonitor.directoryExists(at: $0.dirPath) })?.dirPath
        }

        if let watchDir {
            _ = VnodeMonitor.reuseOrAttach(
                existing: &parentMonitor,
                path: watchDir,
                eventMask: VnodeMonitor.directoryEventMask,
                queue: queue,
                closeGroup: closeGroup,
                onEvent: { [weak self] flags in
                    guard let self, !self.stopped, let target = self.watchedPath else { return }
                    if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                        self.parentMonitor?.cancelOnQueue()
                        self.parentMonitor = nil
                    }
                    let hadFile = self.fileMonitor != nil
                    let existsNow = VnodeMonitor.statIdentity(at: target) != nil
                    self.attachOnQueue()
                    if existsNow && (!hadFile || self.fileMonitor != nil) {
                        self.scheduleNotifyOnQueue()
                    }
                }
            )
        } else {
            parentMonitor?.cancelOnQueue()
            parentMonitor = nil
        }

        // Close TOCTOU window if the target appeared while attaching the parent watch.
        if !attachedFile, VnodeMonitor.statIdentity(at: path) != nil {
            _ = VnodeMonitor.reuseOrAttach(
                existing: &fileMonitor,
                path: path,
                eventMask: Self.fileEventMask,
                queue: queue,
                closeGroup: closeGroup,
                onEvent: { [weak self] flags in
                    guard let self, !self.stopped else { return }
                    if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                        self.fileMonitor?.cancelOnQueue()
                        self.fileMonitor = nil
                        self.attachOnQueue()
                    }
                    self.scheduleNotifyOnQueue()
                }
            )
        }
    }

    private func scheduleNotifyOnQueue() {
        guard !stopped else { return }
        pendingNotify?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pendingNotify = nil
            self.onChange()
        }
        pendingNotify = work
        queue.asyncAfter(deadline: .now() + Self.debounceDelay, execute: work)
    }
}

import Darwin
import Dispatch
import Foundation
import os
import OSLog

/// Queue-reentrancy detection and deadlock-free synchronous dispatch helper for serial I/O queues.
internal enum QueueDispatch {
    private static let queueIDKey = DispatchSpecificKey<ObjectIdentifier>()

    /// Associates `queue` with its own identity marker so `isCurrent(_:)` can detect reentrancy.
    static func mark(_ queue: DispatchQueue) {
        queue.setSpecific(key: queueIDKey, value: ObjectIdentifier(queue))
    }

    /// Returns `true` when the current thread is already executing on `queue`.
    static func isCurrent(_ queue: DispatchQueue) -> Bool {
        DispatchQueue.getSpecific(key: queueIDKey) == ObjectIdentifier(queue)
    }

    /// Executes `work` inline when already running on `queue`, or synchronously via `queue.sync`
    /// otherwise — preventing deadlocks when `stop()` is invoked from `deinit` on `ioQueue`.
    static func sync<T>(on queue: DispatchQueue, _ work: () -> T) -> T {
        if isCurrent(queue) {
            return work()
        }
        return queue.sync(execute: work)
    }
}

/// Stable kernel file identity (`st_dev`, `st_ino`) used to detect atomic file replacement and rotation.
internal struct VnodeIdentity: Equatable, Sendable {
    let dev: dev_t
    let ino: ino_t

    init(stat st: stat) {
        self.dev = st.st_dev
        self.ino = st.st_ino
    }
}

/// Reusable `kqueue` (`EVFILT_VNODE`) file-system monitor encapsulating:
/// - `O_EVTONLY | O_CLOEXEC` descriptor opening and `(st_dev, st_ino)` capture via `fstat`,
/// - `DispatchSourceFileSystemObject` event delivery on a caller-provided serial `DispatchQueue`,
/// - deterministic `Darwin.close(fd)` tracked via `DispatchGroup` so teardown leaks zero descriptors.
internal final class VnodeMonitor: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "VnodeMonitor")

    private struct State: @unchecked Sendable {
        var source: (any DispatchSourceFileSystemObject)?
        var isCancelled = false
    }

    let path: String
    let identity: VnodeIdentity

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Opens `path` with `O_EVTONLY | O_CLOEXEC`, records its `(st_dev, st_ino)`, and immediately
    /// resumes the `DispatchSourceFileSystemObject` on `queue`.
    ///
    /// Call this while executing on `queue` so no event callback can interleave before the caller
    /// finishes post-attach setup (such as storing the monitor or performing an initial read/scan).
    init?(
        path: String,
        eventMask: DispatchSource.FileSystemEvent,
        queue: DispatchQueue,
        closeGroup: DispatchGroup,
        onEvent: @escaping @Sendable (DispatchSource.FileSystemEvent) -> Void
    ) {
        let fd = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err != ENOENT && err != ENOTDIR {
                Self.logger.error("open(O_EVTONLY) failed for \(path, privacy: .public): errno=\(err)")
            }
            return nil
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            Self.logger.error("fstat failed for \(path, privacy: .public): errno=\(err)")
            Darwin.close(fd)
            return nil
        }

        self.path = path
        self.identity = VnodeIdentity(stat: st)

        let vnodeSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: eventMask,
            queue: queue
        )

        closeGroup.enter()
        vnodeSource.setCancelHandler {
            Darwin.close(fd)
            closeGroup.leave()
        }

        vnodeSource.setEventHandler { [weak vnodeSource] in
            guard let vnodeSource else { return }
            onEvent(vnodeSource.data)
        }

        state.withLock { $0.source = vnodeSource }
        vnodeSource.resume()
    }

    deinit {
        cancelIfNeeded()
    }

    /// Idempotently cancels the underlying `DispatchSourceFileSystemObject`.
    /// Thread-safe via `OSAllocatedUnfairLock`.
    func cancelOnQueue() {
        cancelIfNeeded()
    }

    private func cancelIfNeeded() {
        let active: (any DispatchSourceFileSystemObject)? = state.withLock { s in
            guard !s.isCancelled else { return nil }
            s.isCancelled = true
            let existing = s.source
            s.source = nil
            return existing
        }
        active?.cancel()
    }

    /// Queries the current `(st_dev, st_ino)` for `path` via `fstatat(2)`.
    static func statIdentity(at path: String) -> VnodeIdentity? {
        var st = stat()
        guard Darwin.fstatat(AT_FDCWD, path, &st, 0) == 0 else { return nil }
        return VnodeIdentity(stat: st)
    }

    /// Checks whether a directory currently exists at `path` via `fstatat(2)`.
    static func directoryExists(at path: String) -> Bool {
        var st = stat()
        guard Darwin.fstatat(AT_FDCWD, path, &st, 0) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Walks up to `maxDepth` parent directories above `path`, returning `(dirPath, nextChildPath)`
    /// pairs ordered closest-parent first so kqueue watchers can promote dynamically as directories appear.
    static func ancestorCandidates(
        for path: String,
        maxDepth: Int
    ) -> [(dirPath: String, nextChildPath: String)] {
        var result: [(dirPath: String, nextChildPath: String)] = []
        var childPath = path

        for _ in 0 ..< maxDepth {
            let parent = PathUtils.normalize((childPath as NSString).deletingLastPathComponent)
            guard !parent.isEmpty, parent != "/", parent != childPath else { break }
            result.append((dirPath: parent, nextChildPath: childPath))
            childPath = parent
        }
        return result
    }
}

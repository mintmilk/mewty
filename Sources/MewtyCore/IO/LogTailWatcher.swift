import Darwin
import Dispatch
import Foundation
import OSLog

/// A batch of complete UTF-8 lines read incrementally from a watched log file.
public struct LogTailBatch: Sendable, Equatable {
    public let path: String
    public let lines: [String]
    public let isInitial: Bool
    public let currentOffset: UInt64

    public init(path: String, lines: [String], isInitial: Bool, currentOffset: UInt64) {
        self.path = path
        self.lines = lines
        self.isInitial = isInitial
        self.currentOffset = currentOffset
    }
}

/// Zero-polling incremental line tailer powered by macOS `kqueue` (`EVFILT_VNODE`).
///
/// Design guarantees:
/// - **Zero timers / zero polling**: uses a parent-directory `VnodeMonitor` for both delayed
///   initial file creation and post-delete / rotation recreation.
/// - **Atomic replacement & rotation safe**: tracks `(st_dev, st_ino)` from `fstat` and keeps a
///   paired `O_RDONLY` fd so remaining bytes on a rotated/unlinked inode are drained before
///   cleanly switching to the new inode at offset 0.
/// - **Bounded O(chunk) memory**: streams 64KB chunks, enforces `maxLineBytes` on both partial
///   and complete lines, tracks explicit `discardingUntilNewline` framing state, avoids COW buffer
///   doubling, and uses lossy UTF-8 decoding.
/// - **Deterministic fd hygiene**: closes `readFD` and waits for kqueue cancel handlers on `stop()`,
///   with `stopAsync(completion:)` for non-blocking parallel teardown and reentrancy-safe `deinit`.
public final class LogTailWatcher: @unchecked Sendable {
    public static let defaultInitialTailMaxBytes: UInt64 = 2 * 1024 * 1024
    public static let defaultMaxLineBytes: Int = 2 * 1024 * 1024

    private static let readChunkSize = 64 * 1024
    private static let partialBufferResetThreshold = 64 * 1024
    private static let maxLinesPerBatch = 1024
    private static let maxParentAncestorDepth = 8
    private static var fileEventMask: DispatchSource.FileSystemEvent {
        [.extend, .write, .delete, .rename, .revoke]
    }
    private static var parentEventMask: DispatchSource.FileSystemEvent {
        [.write, .extend, .link, .rename, .delete, .revoke]
    }
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "LogTailWatcher")

    public let path: String
    public let initialTailMaxBytes: UInt64
    public let maxLineBytes: Int

    private let ioQueue: DispatchQueue
    private let onBatch: @Sendable (LogTailBatch) -> Void

    private let closeGroup = DispatchGroup()
    private var fileMonitor: VnodeMonitor?
    private var parentMonitor: VnodeMonitor?
    private var readFD: Int32 = -1
    private var attachedIdentity: VnodeIdentity?

    private var offset: UInt64 = 0
    private var readScratchBuffer: [UInt8] = []
    private var partialLineBuffer = Data()
    private var discardingUntilNewline = false
    private var hasCompletedInitialRead = false
    private var stopped = false
    private var started = false

    /// - Parameters:
    ///   - path: Absolute path to the JSONL / log file to tail.
    ///   - initialTailMaxBytes: Maximum bytes to read from the tail on first attach
    ///     (`0` starts at current EOF; `UInt64.max` reads the entire file).
    ///   - maxLineBytes: Maximum allowed byte length for any single line; oversized lines are
    ///     discarded cleanly until the next newline.
    ///   - queue: Optional serial queue for kqueue callbacks & POSIX reads.
    ///   - onBatch: Invoked on `queue` whenever one or more complete lines are available.
    public init(
        path: String,
        initialTailMaxBytes: UInt64 = LogTailWatcher.defaultInitialTailMaxBytes,
        maxLineBytes: Int = LogTailWatcher.defaultMaxLineBytes,
        queue: DispatchQueue? = nil,
        onBatch: @escaping @Sendable (LogTailBatch) -> Void
    ) {
        self.path = PathUtils.normalize(path)
        self.initialTailMaxBytes = initialTailMaxBytes
        self.maxLineBytes = max(1024, maxLineBytes)
        let resolvedQueue = queue ?? DispatchQueue(
            label: "dev.mewty.logtail.\(UUID().uuidString.prefix(8))",
            qos: .utility
        )
        QueueDispatch.mark(resolvedQueue)
        self.ioQueue = resolvedQueue
        self.onBatch = onBatch
    }

    deinit {
        stop()
    }

    /// Current byte offset read so far (thread-safe snapshot for diagnostics & tests).
    public var currentOffset: UInt64 {
        QueueDispatch.sync(on: ioQueue) { offset }
    }

    /// Starts observing the file via `kqueue EVFILT_VNODE` and performs the initial tail read.
    /// If the file does not exist yet, automatically watches its parent directory with zero timers.
    public func start() {
        ioQueue.async { [weak self] in
            guard let self, !self.started, !self.stopped else { return }
            self.started = true
            self.attachOnQueue(isInitialAttach: true)
        }
    }

    /// Immediately reads any unread bytes appended since the last kqueue wakeup (useful for tests
    /// or flush-before-teardown without introducing polling).
    public func readPendingNow() {
        QueueDispatch.sync(on: ioQueue) {
            guard !self.stopped else { return }
            self.started = true
            if self.fileMonitor == nil {
                self.attachOnQueue(isInitialAttach: !self.hasCompletedInitialRead)
                return
            }
            self.readFromAttachedFDOnQueue(isInitial: !self.hasCompletedInitialRead, isFreshAttach: false)
            self.checkForReplacementOnQueue(flags: [])
        }
    }

    /// Stops watching and waits deterministically for all underlying file descriptors to close.
    /// Safe to invoke from `deinit` even when running on `ioQueue` (never deadlocks).
    public func stop() {
        let onQueue = QueueDispatch.isCurrent(ioQueue)
        QueueDispatch.sync(on: ioQueue) {
            self.stopOnQueue()
        }
        if !onQueue {
            _ = closeGroup.wait(timeout: .now() + .milliseconds(250))
        }
    }

    /// Cancels watching asynchronously and invokes `completion` once every underlying fd has closed.
    public func stopAsync(completion: (@Sendable () -> Void)? = nil) {
        let work: @Sendable () -> Void = {
            self.stopOnQueue()
            if let completion {
                self.closeGroup.notify(queue: self.ioQueue, execute: completion)
            }
        }
        if QueueDispatch.isCurrent(ioQueue) {
            work()
        } else {
            ioQueue.async(execute: work)
        }
    }

    // MARK: - Queue-Confined Lifecycle

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        detachFileOnQueue()
        cancelParentMonitorOnQueue()
        readScratchBuffer.removeAll(keepingCapacity: false)
        partialLineBuffer.removeAll(keepingCapacity: false)
        discardingUntilNewline = false
    }

    private func attachOnQueue(isInitialAttach: Bool) {
        guard !stopped, !path.isEmpty else { return }

        // Retry briefly if a concurrent rename occurred between opening `readFD` and `O_EVTONLY`.
        for _ in 0 ..< 3 {
            guard !stopped else { return }

            let openedReadFD = Darwin.open(path, O_RDONLY | O_CLOEXEC)
            if openedReadFD < 0 {
                let err = errno
                if err != ENOENT && err != ENOTDIR {
                    Self.logger.error("open(O_RDONLY) failed for \(self.path, privacy: .public): errno=\(err)")
                }
                if isInitialAttach {
                    // File does not exist at start; any content written once it is created is live.
                    hasCompletedInitialRead = true
                }
                attachParentMonitorForCreationOnQueue()
                return
            }

            var readStat = stat()
            guard Darwin.fstat(openedReadFD, &readStat) == 0 else {
                let err = errno
                Self.logger.error("fstat(readFD) failed for \(self.path, privacy: .public): errno=\(err)")
                Darwin.close(openedReadFD)
                attachParentMonitorForCreationOnQueue()
                return
            }
            guard (readStat.st_mode & S_IFMT) == S_IFREG else {
                Self.logger.warning("Refusing to tail non-regular file at \(self.path, privacy: .public)")
                Darwin.close(openedReadFD)
                attachParentMonitorForCreationOnQueue()
                return
            }
            let readIdentity = VnodeIdentity(stat: readStat)

            guard let monitor = VnodeMonitor(
                path: path,
                eventMask: Self.fileEventMask,
                queue: ioQueue,
                closeGroup: closeGroup,
                onEvent: { [weak self] flags in
                    self?.handleFileEventOnQueue(flags: flags)
                }
            ) else {
                Darwin.close(openedReadFD)
                continue
            }

            guard monitor.identity == readIdentity else {
                // Concurrent atomic replacement occurred between the two opens; retry cleanly.
                monitor.cancelOnQueue()
                Darwin.close(openedReadFD)
                continue
            }

            // Target file is now pinned by both `vnodeMonitor` and `readFD`; release parent monitor.
            cancelParentMonitorOnQueue()
            detachFileOnQueue()

            self.fileMonitor = monitor
            self.readFD = openedReadFD
            self.attachedIdentity = readIdentity

            // `VnodeMonitor` resumed before reading so any concurrent write is guaranteed to fire
            // a follow-up kqueue callback on `ioQueue` right after this read completes.
            readFromAttachedFDOnQueue(
                isInitial: isInitialAttach && !hasCompletedInitialRead,
                isFreshAttach: true
            )
            return
        }

        // Fallback if path churned continuously during attach.
        attachParentMonitorForCreationOnQueue()
    }

    private func handleFileEventOnQueue(flags: DispatchSource.FileSystemEvent) {
        guard !stopped else { return }

        // Always drain any remaining bytes from the currently attached inode first (including
        // final writes appended to an old inode right before rename/unlink).
        readFromAttachedFDOnQueue(isInitial: false, isFreshAttach: false)
        if flags.isEmpty || !flags.isDisjoint(with: [.delete, .rename, .revoke]) {
            checkForReplacementOnQueue(flags: flags)
        }
    }

    private func checkForReplacementOnQueue(flags: DispatchSource.FileSystemEvent) {
        guard !stopped else { return }

        let currentPathIdentity = VnodeMonitor.statIdentity(at: path)
        let inodeReplaced: Bool = {
            guard let attachedIdentity, let currentPathIdentity else { return false }
            return currentPathIdentity != attachedIdentity
        }()

        // If `path` still resolves to the exact same inode and wasn't revoked (e.g. a separate
        // hardlink was unlinked), keep tailing without resetting `offset`.
        let invalidated = flags.contains(.revoke)
            || currentPathIdentity == nil
            || inodeReplaced

        guard invalidated else { return }

        detachFileOnQueue()
        resetFramingStateOnQueue()

        if currentPathIdentity != nil {
            // New file already exists at `path` (atomic rename replacement): attach immediately!
            attachOnQueue(isInitialAttach: false)
        } else {
            // File was deleted or moved away: watch parent directory until recreated (zero timers).
            attachParentMonitorForCreationOnQueue()
        }
    }

    private func attachParentMonitorForCreationOnQueue() {
        guard !stopped else { return }

        let ancestors = VnodeMonitor.ancestorCandidates(for: path, maxDepth: Self.maxParentAncestorDepth)
        for _ in 0 ..< (ancestors.count + 2) {
            guard !stopped else { return }

            if VnodeMonitor.statIdentity(at: path) != nil {
                attachOnQueue(isInitialAttach: false)
                return
            }

            var attachedAncestor: (dirPath: String, nextChildPath: String)?
            for candidate in ancestors {
                guard VnodeMonitor.directoryExists(at: candidate.dirPath) else { continue }
                if let existing = parentMonitor,
                   existing.path == candidate.dirPath,
                   VnodeMonitor.statIdentity(at: candidate.dirPath) == existing.identity
                {
                    attachedAncestor = candidate
                    break
                }
                cancelParentMonitorOnQueue()
                if let newParent = VnodeMonitor(
                    path: candidate.dirPath,
                    eventMask: Self.parentEventMask,
                    queue: ioQueue,
                    closeGroup: closeGroup,
                    onEvent: { [weak self] flags in
                        self?.handleParentEventOnQueue(flags: flags)
                    }
                ) {
                    parentMonitor = newParent
                    attachedAncestor = candidate
                    break
                }
            }

            // Close TOCTOU window: if the next directory or target file appeared while attaching,
            // promote immediately rather than waiting forever.
            if VnodeMonitor.statIdentity(at: path) != nil {
                attachOnQueue(isInitialAttach: false)
                return
            }
            if let attachedAncestor,
               attachedAncestor.nextChildPath != path,
               VnodeMonitor.directoryExists(at: attachedAncestor.nextChildPath)
            {
                continue
            }
            return
        }
    }

    private func handleParentEventOnQueue(flags: DispatchSource.FileSystemEvent) {
        guard !stopped else { return }

        if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
            cancelParentMonitorOnQueue()
        }

        if VnodeMonitor.statIdentity(at: path) != nil {
            attachOnQueue(isInitialAttach: false)
        } else {
            attachParentMonitorForCreationOnQueue()
        }
    }

    private func detachFileOnQueue() {
        attachedIdentity = nil
        if let active = fileMonitor {
            fileMonitor = nil
            active.cancelOnQueue()
        }
        if readFD >= 0 {
            Darwin.close(readFD)
            readFD = -1
        }
    }

    private func cancelParentMonitorOnQueue() {
        if let active = parentMonitor {
            parentMonitor = nil
            active.cancelOnQueue()
        }
    }

    private func resetFramingStateOnQueue() {
        offset = 0
        partialLineBuffer.removeAll(keepingCapacity: false)
        discardingUntilNewline = false
    }

    // MARK: - Bounded Streaming Reader & Line Framer

    private func readFromAttachedFDOnQueue(isInitial: Bool, isFreshAttach: Bool) {
        guard !stopped, readFD >= 0 else { return }

        var st = stat()
        guard Darwin.fstat(readFD, &st) == 0 else {
            let err = errno
            Self.logger.error("fstat failed during read for \(self.path, privacy: .public): errno=\(err)")
            return
        }
        let fileSize = st.st_size > 0 ? UInt64(st.st_size) : 0

        if isInitial {
            hasCompletedInitialRead = true
            if initialTailMaxBytes == 0 {
                offset = fileSize
                partialLineBuffer.removeAll(keepingCapacity: false)
                discardingUntilNewline = false
                return
            }
            if fileSize > initialTailMaxBytes {
                offset = fileSize - initialTailMaxBytes
                partialLineBuffer.removeAll(keepingCapacity: false)
                // Starting mid-file: discard bytes up to and including the first newline so
                // a truncated line tail is never emitted as a corrupted bogus line.
                discardingUntilNewline = true
            }
        } else if isFreshAttach {
            // Delayed creation or atomic rotation onto a new inode: still cap the initial catch-up
            // read so a huge rotated/pre-populated file never blocks `ioQueue` with multi-MB sync I/O.
            let attachCap = initialTailMaxBytes > 0 ? initialTailMaxBytes : Self.defaultInitialTailMaxBytes
            if fileSize > attachCap {
                offset = fileSize - attachCap
                partialLineBuffer.removeAll(keepingCapacity: false)
                discardingUntilNewline = true
            }
        } else if fileSize < offset {
            // File was truncated or rewritten in place.
            resetFramingStateOnQueue()
        }

        guard fileSize > offset else { return }

        guard Darwin.lseek(readFD, off_t(offset), SEEK_SET) >= 0 else {
            let err = errno
            Self.logger.error("lseek failed for \(self.path, privacy: .public) offset=\(self.offset): errno=\(err)")
            return
        }

        if readScratchBuffer.count != Self.readChunkSize {
            readScratchBuffer = [UInt8](repeating: 0, count: Self.readChunkSize)
        }
        var pendingLines: [String] = []

        while !stopped {
            let bytesRead = readScratchBuffer.withUnsafeMutableBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return Darwin.read(readFD, base, buf.count)
            }
            if bytesRead > 0 {
                offset += UInt64(bytesRead)
                frameChunk(readScratchBuffer[0 ..< bytesRead], into: &pendingLines)
                if pendingLines.count >= Self.maxLinesPerBatch {
                    emitBatch(pendingLines, isInitial: isInitial)
                    pendingLines.removeAll(keepingCapacity: true)
                }
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                let err = errno
                Self.logger.error("read failed for \(self.path, privacy: .public): errno=\(err)")
                break
            }
        }

        if !pendingLines.isEmpty {
            emitBatch(pendingLines, isInitial: isInitial)
        }
    }

    private func frameChunk(_ slice: ArraySlice<UInt8>, into lines: inout [String]) {
        let newline: UInt8 = 0x0A
        var cursor = slice.startIndex

        while cursor < slice.endIndex {
            if discardingUntilNewline {
                if let nlIndex = slice[cursor...].firstIndex(of: newline) {
                    discardingUntilNewline = false
                    cursor = slice.index(after: nlIndex)
                } else {
                    return
                }
                continue
            }

            if let nlIndex = slice[cursor...].firstIndex(of: newline) {
                let segment = slice[cursor ..< nlIndex]
                let totalLineBytes = partialLineBuffer.count + segment.count

                if totalLineBytes > maxLineBytes {
                    Self.logger.warning(
                        "Dropping oversized line (\(totalLineBytes) bytes > \(self.maxLineBytes)) in \(self.path, privacy: .public)"
                    )
                    resetPartialBuffer()
                } else if partialLineBuffer.isEmpty {
                    // Fast path: line lies completely within `slice` (zero extra buffer copy).
                    var lineEnd = nlIndex
                    if lineEnd > cursor, slice[slice.index(before: lineEnd)] == 0x0D {
                        lineEnd = slice.index(before: lineEnd)
                    }
                    if lineEnd > cursor {
                        lines.append(String(decoding: slice[cursor ..< lineEnd], as: UTF8.self))
                    }
                } else {
                    partialLineBuffer.append(contentsOf: segment)
                    if partialLineBuffer.last == 0x0D {
                        partialLineBuffer.removeLast()
                    }
                    if !partialLineBuffer.isEmpty {
                        lines.append(String(decoding: partialLineBuffer, as: UTF8.self))
                    }
                    resetPartialBuffer()
                }

                cursor = slice.index(after: nlIndex)
            } else {
                let segment = slice[cursor ..< slice.endIndex]
                let projected = partialLineBuffer.count + segment.count
                if projected > maxLineBytes {
                    Self.logger.warning(
                        "Line exceeded maxLineBytes (\(self.maxLineBytes)) in \(self.path, privacy: .public); discarding until newline"
                    )
                    resetPartialBuffer()
                    discardingUntilNewline = true
                } else {
                    partialLineBuffer.append(contentsOf: segment)
                }
                return
            }
        }
    }

    private func resetPartialBuffer() {
        if partialLineBuffer.count > Self.partialBufferResetThreshold {
            partialLineBuffer = Data()
        } else {
            partialLineBuffer.removeAll(keepingCapacity: true)
        }
    }

    private func emitBatch(_ lines: [String], isInitial: Bool) {
        onBatch(
            LogTailBatch(
                path: path,
                lines: lines,
                isInitial: isInitial,
                currentOffset: offset
            )
        )
    }
}

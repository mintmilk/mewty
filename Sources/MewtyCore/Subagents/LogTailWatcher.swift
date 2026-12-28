import Darwin
import Dispatch
import Foundation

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
/// - Maintains only a `UInt64` byte offset and bounded partial-line buffer (O(delta) memory).
/// - Never re-reads historical bytes on append; reads directly from `lseek(offset)` in 64KB chunks.
/// - Handles file truncation, atomic replacement/rotation, and delayed creation.
/// - Synchronously waits for `kqueue` cancel handler `close(fd)` on `stop()`, ensuring zero leaked fds.
public final class LogTailWatcher: @unchecked Sendable {
    public static let defaultInitialTailMaxBytes: UInt64 = 2 * 1024 * 1024
    private static let maxPartialLineBytes = 4 * 1024 * 1024
    private static let readChunkSize = 64 * 1024

    public let path: String
    public let initialTailMaxBytes: UInt64

    private let ioQueue: DispatchQueue
    private let onBatch: @Sendable (LogTailBatch) -> Void

    private let closeGroup = DispatchGroup()
    private var source: (any DispatchSourceFileSystemObject)?
    private var pendingReattachWorkItem: DispatchWorkItem?
    private var offset: UInt64 = 0
    private var partialLineBuffer = Data()
    private var hasCompletedInitialRead = false
    private var stopped = false
    private var started = false

    /// - Parameters:
    ///   - path: Absolute path to the JSONL / log file to tail.
    ///   - initialTailMaxBytes: Maximum bytes to read from the tail on first attach
    ///     (`0` starts at current EOF; `UInt64.max` reads the entire file).
    ///   - queue: Optional serial queue for kqueue callbacks & POSIX reads.
    ///   - onBatch: Invoked on `queue` whenever one or more complete lines are available.
    public init(
        path: String,
        initialTailMaxBytes: UInt64 = LogTailWatcher.defaultInitialTailMaxBytes,
        queue: DispatchQueue? = nil,
        onBatch: @escaping @Sendable (LogTailBatch) -> Void
    ) {
        self.path = path
        self.initialTailMaxBytes = initialTailMaxBytes
        self.ioQueue = queue ?? DispatchQueue(label: "dev.mewty.logtail.\(UUID().uuidString.prefix(8))", qos: .utility)
        self.onBatch = onBatch
    }

    deinit {
        stop()
    }

    /// Current byte offset read so far (thread-safe snapshot for diagnostics & tests).
    public var currentOffset: UInt64 {
        ioQueue.sync { offset }
    }

    /// Starts observing the file via `kqueue EVFILT_VNODE` and performs the initial tail read.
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
        ioQueue.sync {
            guard !self.stopped else { return }
            self.readIncrementalOnQueue(isInitial: !self.hasCompletedInitialRead)
        }
    }

    /// Stops watching and waits deterministically for the underlying `O_EVTONLY` fd to close.
    public func stop() {
        ioQueue.sync {
            guard !self.stopped else { return }
            self.stopped = true
            self.pendingReattachWorkItem?.cancel()
            self.pendingReattachWorkItem = nil
            if let src = self.source {
                self.source = nil
                src.cancel()
            }
            self.partialLineBuffer.removeAll(keepingCapacity: false)
        }
        _ = closeGroup.wait(timeout: .now() + .milliseconds(250))
    }

    // MARK: - Queue-Confined Internals

    private func attachOnQueue(isInitialAttach: Bool) {
        guard !stopped else { return }

        let vnodeFD = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
        guard vnodeFD >= 0 else {
            // If file was momentarily rotated away, schedule one bounded reattach attempt.
            if !isInitialAttach {
                scheduleReattachOnQueue(delayMs: 150)
            }
            return
        }

        // Read existing bytes before resuming kqueue so we never miss writes between open and resume.
        readIncrementalOnQueue(isInitial: isInitialAttach && !hasCompletedInitialRead)

        let vnodeSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: vnodeFD,
            eventMask: [.extend, .write, .delete, .rename, .attrib],
            queue: ioQueue
        )

        closeGroup.enter()
        let group = closeGroup
        vnodeSource.setCancelHandler {
            Darwin.close(vnodeFD)
            group.leave()
        }

        vnodeSource.setEventHandler { [weak self, weak vnodeSource] in
            guard let self, !self.stopped else { return }
            let flags = vnodeSource?.data ?? []
            self.readIncrementalOnQueue(isInitial: false)
            if flags.contains(.delete) || flags.contains(.rename) {
                self.handleRotationOnQueue()
            }
        }

        source = vnodeSource
        vnodeSource.resume()
    }

    private func handleRotationOnQueue() {
        guard !stopped else { return }
        if let src = source {
            source = nil
            src.cancel()
        }
        offset = 0
        partialLineBuffer.removeAll(keepingCapacity: false)
        scheduleReattachOnQueue(delayMs: 120)
    }

    private func scheduleReattachOnQueue(delayMs: Int) {
        guard !stopped else { return }
        pendingReattachWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pendingReattachWorkItem = nil
            self.attachOnQueue(isInitialAttach: false)
        }
        pendingReattachWorkItem = work
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    private func readIncrementalOnQueue(isInitial: Bool) {
        guard !stopped else { return }

        let readFD = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard readFD >= 0 else { return }
        defer { Darwin.close(readFD) }

        var st = stat()
        guard Darwin.fstat(readFD, &st) == 0 else { return }
        let fileSize = st.st_size > 0 ? UInt64(st.st_size) : 0

        if isInitial {
            hasCompletedInitialRead = true
            if initialTailMaxBytes == 0 {
                offset = fileSize
                return
            }
            if fileSize > initialTailMaxBytes {
                offset = fileSize - initialTailMaxBytes
            }
        } else if fileSize < offset {
            // File was truncated or rewritten in place.
            offset = 0
            partialLineBuffer.removeAll(keepingCapacity: false)
        }

        guard fileSize > offset else { return }

        let startedMidFile = isInitial && offset > 0
        guard Darwin.lseek(readFD, off_t(offset), SEEK_SET) >= 0 else { return }

        var chunk = [UInt8](repeating: 0, count: Self.readChunkSize)
        var newData = Data()
        let expectedBytes = Int(min(fileSize - offset, 8 * 1024 * 1024))
        newData.reserveCapacity(expectedBytes)

        while true {
            let bytesRead = Darwin.read(readFD, &chunk, chunk.count)
            if bytesRead > 0 {
                newData.append(contentsOf: chunk[0 ..< bytesRead])
                offset += UInt64(bytesRead)
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }

        guard !newData.isEmpty else { return }

        var combined: Data
        if startedMidFile {
            // Discard the potentially truncated first line when starting mid-file.
            guard let firstNL = newData.firstIndex(of: 0x0A) else {
                return
            }
            let afterNL = newData.index(after: firstNL)
            combined = afterNL < newData.endIndex ? Data(newData[afterNL...]) : Data()
        } else if partialLineBuffer.isEmpty {
            combined = newData
        } else {
            combined = partialLineBuffer
            combined.append(newData)
            partialLineBuffer.removeAll(keepingCapacity: true)
        }

        var lines: [String] = []
        let newline: UInt8 = 0x0A
        var start = combined.startIndex
        while let nlIndex = combined[start...].firstIndex(of: newline) {
            var lineEnd = nlIndex
            // Strip optional trailing CR (`\r\n`)
            if lineEnd > start, combined[combined.index(before: lineEnd)] == 0x0D {
                lineEnd = combined.index(before: lineEnd)
            }
            if lineEnd > start,
               let line = String(data: combined[start ..< lineEnd], encoding: .utf8)
            {
                lines.append(line)
            }
            start = combined.index(after: nlIndex)
        }

        if start < combined.endIndex {
            let remainderCount = combined.distance(from: start, to: combined.endIndex)
            if remainderCount <= Self.maxPartialLineBytes {
                partialLineBuffer = Data(combined[start...])
            } else {
                partialLineBuffer.removeAll(keepingCapacity: false)
            }
        }

        if !lines.isEmpty {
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
}

/// Zero-polling directory monitor powered by `kqueue` (`EVFILT_VNODE`) that detects newly
/// created and updated files inside a target directory (e.g. Claude's `<session>/subagents/`).
///
/// If the target directory does not exist yet at `start()` time, automatically watches the
/// nearest existing ancestor directory (up to 2 levels up) and promotes the watch onto the
/// target directory the moment it is created.
public final class DirectoryFileWatcher: @unchecked Sendable {
    public struct ChangeSet: Sendable, Equatable {
        public let addedFiles: [URL]
        public let modifiedFiles: [URL]
        public let isInitial: Bool

        public init(addedFiles: [URL], modifiedFiles: [URL], isInitial: Bool) {
            self.addedFiles = addedFiles
            self.modifiedFiles = modifiedFiles
            self.isInitial = isInitial
        }
    }

    private struct FileFingerprint: Equatable {
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    public let targetDirectoryPath: String

    private let ioQueue: DispatchQueue
    private let fileFilter: @Sendable (String) -> Bool
    private let onChanges: @Sendable (ChangeSet) -> Void

    private let closeGroup = DispatchGroup()
    private var watchedPath: String?
    private var isWatchingTarget = false
    private var source: (any DispatchSourceFileSystemObject)?
    private var knownFiles: [String: FileFingerprint] = [:]
    private var hasScannedTarget = false
    private var started = false
    private var stopped = false

    public init(
        directoryPath: String,
        queue: DispatchQueue? = nil,
        fileFilter: @escaping @Sendable (String) -> Bool = { _ in true },
        onChanges: @escaping @Sendable (ChangeSet) -> Void
    ) {
        self.targetDirectoryPath = directoryPath
        self.ioQueue = queue ?? DispatchQueue(label: "dev.mewty.dirwatch.\(UUID().uuidString.prefix(8))", qos: .utility)
        self.fileFilter = fileFilter
        self.onChanges = onChanges
    }

    deinit {
        stop()
    }

    public func start() {
        ioQueue.async { [weak self] in
            guard let self, !self.started, !self.stopped else { return }
            self.started = true
            self.attachBestAvailableOnQueue()
        }
    }

    public func scanNow() {
        ioQueue.sync {
            guard !self.stopped else { return }
            if !self.isWatchingTarget && Self.directoryExists(at: self.targetDirectoryPath) {
                self.attachBestAvailableOnQueue()
            } else if self.isWatchingTarget {
                self.scanTargetDirectoryOnQueue(isInitial: !self.hasScannedTarget)
            }
        }
    }

    public func stop() {
        ioQueue.sync {
            guard !self.stopped else { return }
            self.stopped = true
            self.cancelCurrentSourceOnQueue()
            self.knownFiles.removeAll(keepingCapacity: false)
        }
        _ = closeGroup.wait(timeout: .now() + .milliseconds(250))
    }

    // MARK: - Queue-Confined Internals

    private func attachBestAvailableOnQueue() {
        guard !stopped else { return }

        // Bounded promotion loop eliminates the TOCTOU window when `mkdir -p` creates
        // an intermediate directory and the target directory in back-to-back syscalls.
        for _ in 0 ..< 4 {
            guard !stopped else { return }

            if Self.directoryExists(at: targetDirectoryPath) {
                attachDirectoryOnQueue(path: targetDirectoryPath, isTarget: true)
                scanTargetDirectoryOnQueue(isInitial: !hasScannedTarget)
                return
            }

            // Target doesn't exist yet (e.g. `<session-id>/subagents/` before first subagent launch).
            // Walk up to 2 ancestor levels to wait via kqueue for directory creation (zero polling).
            let targetURL = URL(fileURLWithPath: targetDirectoryPath, isDirectory: true)
            let parentURL = targetURL.deletingLastPathComponent()
            let grandParentURL = parentURL.deletingLastPathComponent()

            let candidates: [(dirPath: String, nextChildPath: String)] = [
                (parentURL.path, targetDirectoryPath),
                (grandParentURL.path, parentURL.path),
            ]

            var attachedAncestor: (dirPath: String, nextChildPath: String)?
            for candidate in candidates {
                guard !candidate.dirPath.isEmpty, candidate.dirPath != "/" else { continue }
                if Self.directoryExists(at: candidate.dirPath) {
                    if watchedPath != candidate.dirPath || source == nil {
                        attachDirectoryOnQueue(path: candidate.dirPath, isTarget: false)
                    }
                    attachedAncestor = candidate
                    break
                }
            }

            // Post-resume TOCTOU re-check: if the next child or target appeared while we were
            // opening/resuming the ancestor watch, immediately promote instead of waiting forever.
            if let attachedAncestor,
               Self.directoryExists(at: attachedAncestor.nextChildPath)
                || Self.directoryExists(at: targetDirectoryPath)
            {
                continue
            }
            return
        }
    }

    private func attachDirectoryOnQueue(path: String, isTarget: Bool) {
        guard !stopped else { return }
        if watchedPath == path && source != nil {
            isWatchingTarget = isTarget
            return
        }

        cancelCurrentSourceOnQueue()

        let dirFD = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
        guard dirFD >= 0 else { return }

        watchedPath = path
        isWatchingTarget = isTarget

        let vnodeSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD,
            eventMask: [.write, .extend, .link, .rename, .delete],
            queue: ioQueue
        )

        closeGroup.enter()
        let group = closeGroup
        vnodeSource.setCancelHandler {
            Darwin.close(dirFD)
            group.leave()
        }

        vnodeSource.setEventHandler { [weak self, weak vnodeSource] in
            guard let self, !self.stopped else { return }
            let flags = vnodeSource?.data ?? []
            if self.isWatchingTarget {
                if flags.contains(.delete) || flags.contains(.rename) {
                    self.cancelCurrentSourceOnQueue()
                    self.attachBestAvailableOnQueue()
                } else {
                    self.scanTargetDirectoryOnQueue(isInitial: false)
                }
            } else {
                // Ancestor changed: check if intermediate or target directory now exists.
                self.attachBestAvailableOnQueue()
            }
        }

        source = vnodeSource
        vnodeSource.resume()
    }

    private func cancelCurrentSourceOnQueue() {
        watchedPath = nil
        isWatchingTarget = false
        if let src = source {
            source = nil
            src.cancel()
        }
    }

    private func scanTargetDirectoryOnQueue(isInitial: Bool) {
        guard !stopped else { return }
        hasScannedTarget = true

        let targetURL = URL(fileURLWithPath: targetDirectoryPath, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: targetURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var added: [URL] = []
        var modified: [URL] = []

        for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            guard fileFilter(name) else { continue }

            var st = stat()
            guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                continue
            }

            let fp = FileFingerprint(
                size: Int64(st.st_size),
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )

            if let previous = knownFiles[name] {
                if previous != fp {
                    knownFiles[name] = fp
                    modified.append(url)
                }
            } else {
                knownFiles[name] = fp
                added.append(url)
            }
        }

        if !added.isEmpty || !modified.isEmpty {
            onChanges(ChangeSet(addedFiles: added, modifiedFiles: modified, isInitial: isInitial))
        }
    }

    private static func directoryExists(at path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }
}

import Darwin
import Dispatch
import Foundation
import OSLog

/// Zero-polling directory monitor powered by `kqueue` (`EVFILT_VNODE`) that detects newly
/// created and updated files inside a target directory (e.g. Claude's `<session>/subagents/`).
///
/// Design guarantees:
/// - If the target directory does not exist yet at `start()` time, walks dynamically up to
///   `maxAncestorDepth` ancestor directories and promotes the watch onto the target the instant
///   it is created — with zero polling timers.
/// - Distinguishes `didExistAtStart` from `hasScannedTarget` so delayed mid-session creation of
///   the target directory emits live events (`isInitial == false`), not historical replay.
/// - Handles `.delete`/`.rename`/`.revoke` on both target and ancestor watches cleanly.
/// - Prunes deleted filenames from `knownFiles` so memory stays bounded over long sessions.
/// - Uses `opendir` + `fstatat` for a single `stat` per filtered entry, tracking `(st_ino, size, mtime)`.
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
        let ino: ino_t
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    public static let defaultMaxAncestorDepth = 8
    private static let logger = Logger(subsystem: "dev.mewty", category: "DirectoryFileWatcher")
    private static var eventMask: DispatchSource.FileSystemEvent {
        [.write, .extend, .link, .rename, .delete, .revoke]
    }

    public let targetDirectoryPath: String
    public let maxAncestorDepth: Int

    private let ioQueue: DispatchQueue
    private let fileFilter: @Sendable (String) -> Bool
    private let onChanges: @Sendable (ChangeSet) -> Void

    private let closeGroup = DispatchGroup()
    private var monitor: VnodeMonitor?
    private var isWatchingTarget = false
    private var knownFiles: [String: FileFingerprint] = [:]
    private var didExistAtStart = false
    private var hasScannedTarget = false
    private var started = false
    private var stopped = false

    public init(
        directoryPath: String,
        maxAncestorDepth: Int = DirectoryFileWatcher.defaultMaxAncestorDepth,
        queue: DispatchQueue? = nil,
        fileFilter: @escaping @Sendable (String) -> Bool = { _ in true },
        onChanges: @escaping @Sendable (ChangeSet) -> Void
    ) {
        self.targetDirectoryPath = PathUtils.normalize(directoryPath)
        self.maxAncestorDepth = max(1, maxAncestorDepth)
        let resolvedQueue = queue ?? DispatchQueue(
            label: "dev.mewty.dirwatch.\(UUID().uuidString.prefix(8))",
            qos: .utility
        )
        QueueDispatch.mark(resolvedQueue)
        self.ioQueue = resolvedQueue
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
            self.didExistAtStart = VnodeMonitor.directoryExists(at: self.targetDirectoryPath)
            self.attachBestAvailableOnQueue()
        }
    }

    public func scanNow() {
        QueueDispatch.sync(on: ioQueue) {
            guard !self.stopped else { return }
            if !self.started {
                self.didExistAtStart = VnodeMonitor.directoryExists(at: self.targetDirectoryPath)
            }
            if !self.isWatchingTarget && VnodeMonitor.directoryExists(at: self.targetDirectoryPath) {
                self.attachBestAvailableOnQueue()
            } else if self.isWatchingTarget {
                let isInitial = !self.hasScannedTarget && self.didExistAtStart
                self.scanTargetDirectoryOnQueue(isInitial: isInitial)
            }
        }
    }

    /// Stops watching and waits deterministically for the underlying `O_EVTONLY` fd to close.
    /// Safe to invoke from `deinit` even on `ioQueue` without deadlocking.
    public func stop() {
        let onQueue = QueueDispatch.isCurrent(ioQueue)
        QueueDispatch.sync(on: ioQueue) {
            self.stopOnQueue()
        }
        if !onQueue {
            _ = closeGroup.wait(timeout: .now() + .milliseconds(250))
        }
    }

    /// Cancels watching asynchronously and invokes `completion` once the underlying fd is closed.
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

    // MARK: - Queue-Confined Internals

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        cancelCurrentMonitorOnQueue()
        knownFiles.removeAll(keepingCapacity: false)
    }

    private func attachBestAvailableOnQueue() {
        guard !stopped, !targetDirectoryPath.isEmpty else { return }

        let ancestorChain = Self.ancestorCandidates(
            for: targetDirectoryPath,
            maxDepth: maxAncestorDepth
        )
        let maxPromotionAttempts = ancestorChain.count + 2

        // Bounded promotion loop closes the TOCTOU window when `mkdir -p` creates multiple
        // nested directories in back-to-back syscalls.
        for _ in 0 ..< maxPromotionAttempts {
            guard !stopped else { return }

            if VnodeMonitor.directoryExists(at: targetDirectoryPath) {
                if attachDirectoryOnQueue(path: targetDirectoryPath, isTarget: true) {
                    let isInitial = !hasScannedTarget && didExistAtStart
                    scanTargetDirectoryOnQueue(isInitial: isInitial)
                    return
                }
            }

            var attachedCandidate: (dirPath: String, nextChildPath: String)?
            for candidate in ancestorChain {
                if VnodeMonitor.directoryExists(at: candidate.dirPath) {
                    if attachDirectoryOnQueue(path: candidate.dirPath, isTarget: false) {
                        attachedCandidate = candidate
                        break
                    }
                }
            }

            // Post-attach TOCTOU re-check: if the next child or target appeared while attaching
            // the ancestor watch, immediately promote instead of waiting indefinitely.
            if let attachedCandidate,
               VnodeMonitor.directoryExists(at: attachedCandidate.nextChildPath)
                || VnodeMonitor.directoryExists(at: targetDirectoryPath)
            {
                continue
            }
            return
        }
    }

    @discardableResult
    private func attachDirectoryOnQueue(path: String, isTarget: Bool) -> Bool {
        guard !stopped else { return false }

        // Reuse existing monitor only if it still points to the same path AND same inode.
        if let existing = monitor,
           existing.path == path,
           let currentIdentity = VnodeMonitor.statIdentity(at: path),
           currentIdentity == existing.identity
        {
            isWatchingTarget = isTarget
            return true
        }

        cancelCurrentMonitorOnQueue()

        guard let newMonitor = VnodeMonitor(
            path: path,
            eventMask: Self.eventMask,
            queue: ioQueue,
            closeGroup: closeGroup,
            onEvent: { [weak self] flags in
                self?.handleVnodeEventOnQueue(flags: flags)
            }
        ) else {
            return false
        }

        monitor = newMonitor
        isWatchingTarget = isTarget
        return true
    }

    private func handleVnodeEventOnQueue(flags: DispatchSource.FileSystemEvent) {
        guard !stopped else { return }

        if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
            let wasTarget = isWatchingTarget
            cancelCurrentMonitorOnQueue()
            if wasTarget {
                knownFiles.removeAll(keepingCapacity: false)
            }
            attachBestAvailableOnQueue()
            return
        }

        if isWatchingTarget {
            scanTargetDirectoryOnQueue(isInitial: false)
        } else {
            attachBestAvailableOnQueue()
        }
    }

    private func cancelCurrentMonitorOnQueue() {
        isWatchingTarget = false
        if let active = monitor {
            monitor = nil
            active.cancelOnQueue()
        }
    }

    private func scanTargetDirectoryOnQueue(isInitial: Bool) {
        guard !stopped else { return }
        hasScannedTarget = true

        guard let dir = Darwin.opendir(targetDirectoryPath) else {
            let err = errno
            if err != ENOENT && err != ENOTDIR {
                Self.logger.error("opendir failed for \(self.targetDirectoryPath, privacy: .public): errno=\(err)")
            }
            return
        }
        defer { Darwin.closedir(dir) }

        let dirFD = Darwin.dirfd(dir)
        guard dirFD >= 0 else { return }

        var matched: [(name: String, fingerprint: FileFingerprint)] = []
        var seenNames = Set<String>()

        while let entry = Darwin.readdir(dir) {
            let maxLen = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let nameLen = min(Int(entry.pointee.d_namlen), maxLen)
            guard nameLen > 0 else { continue }

            guard let name = withUnsafePointer(to: &entry.pointee.d_name, { ptr in
                StringSanitizers.decodeFixedCString(from: UnsafeRawBufferPointer(start: ptr, count: nameLen))
            }) else {
                continue
            }

            // Skip `.`, `..`, and hidden files.
            if name.hasPrefix(".") { continue }
            guard fileFilter(name) else { continue }

            var st = stat()
            guard Darwin.fstatat(dirFD, name, &st, 0) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG
            else {
                continue
            }

            let fp = FileFingerprint(
                ino: st.st_ino,
                size: Int64(st.st_size),
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
            seenNames.insert(name)
            matched.append((name, fp))
        }

        // Prune deleted files from `knownFiles` so long-running sessions never leak memory.
        if knownFiles.count != seenNames.count || !seenNames.isSubset(of: knownFiles.keys) {
            for existingName in Array(knownFiles.keys) where !seenNames.contains(existingName) {
                knownFiles.removeValue(forKey: existingName)
            }
        }

        matched.sort { $0.name < $1.name }

        let targetURL = URL(fileURLWithPath: targetDirectoryPath, isDirectory: true)
        var added: [URL] = []
        var modified: [URL] = []

        for item in matched {
            if let previous = knownFiles[item.name] {
                if previous != item.fingerprint {
                    knownFiles[item.name] = item.fingerprint
                    modified.append(targetURL.appendingPathComponent(item.name, isDirectory: false))
                }
            } else {
                knownFiles[item.name] = item.fingerprint
                added.append(targetURL.appendingPathComponent(item.name, isDirectory: false))
            }
        }

        if !added.isEmpty || !modified.isEmpty {
            onChanges(ChangeSet(addedFiles: added, modifiedFiles: modified, isInitial: isInitial))
        }
    }

    private static func ancestorCandidates(
        for targetPath: String,
        maxDepth: Int
    ) -> [(dirPath: String, nextChildPath: String)] {
        var result: [(dirPath: String, nextChildPath: String)] = []
        var childPath = targetPath

        for _ in 0 ..< maxDepth {
            let parent = PathUtils.normalize((childPath as NSString).deletingLastPathComponent)
            guard !parent.isEmpty, parent != "/", parent != childPath else { break }
            result.append((dirPath: parent, nextChildPath: childPath))
            childPath = parent
        }
        return result
    }
}

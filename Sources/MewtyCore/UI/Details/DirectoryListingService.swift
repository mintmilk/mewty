import Darwin
import Foundation

/// Single entry returned by `DirectoryListingService`.
public struct DirectoryEntry: Equatable, Sendable {
    public let name: String
    public let path: String
    public let isDirectory: Bool

    public init(name: String, path: String, isDirectory: Bool) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
    }
}

/// Bounded directory listing snapshot with overflow metadata and directory mtime.
public struct DirectoryListingResult: Equatable, Sendable {
    public let directoryPath: String
    public let entries: [DirectoryEntry]
    public let totalCount: Int
    public let overflowCount: Int
    public let modificationDate: Date?

    public init(
        directoryPath: String,
        entries: [DirectoryEntry],
        totalCount: Int,
        overflowCount: Int,
        modificationDate: Date?
    ) {
        self.directoryPath = directoryPath
        self.entries = entries
        self.totalCount = totalCount
        self.overflowCount = overflowCount
        self.modificationDate = modificationDate
    }

    public static func empty(directoryPath: String = "") -> DirectoryListingResult {
        DirectoryListingResult(
            directoryPath: directoryPath,
            entries: [],
            totalCount: 0,
            overflowCount: 0,
            modificationDate: nil
        )
    }
}

/// Async off-`@MainActor` single-level directory enumeration service with nanosecond-accurate
/// `mtime` + inode cache invalidation so creating/deleting files in the active working directory
/// automatically refreshes the Details inspector without blocking UI rendering.
public actor DirectoryListingService {
    public static let defaultMaxItems = 32

    private struct DirectorySignature: Equatable {
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let inode: UInt64

        var modificationDate: Date {
            Date(timeIntervalSince1970: Double(mtimeSeconds) + Double(mtimeNanoseconds) / 1_000_000_000.0)
        }
    }

    private struct CacheEntry {
        let signature: DirectorySignature
        let maxItems: Int
        let result: DirectoryListingResult
        var lastAccessCounter: UInt64
    }

    private let maxCachedDirectories: Int
    private var cache: [String: CacheEntry] = [:]
    private var accessCounter: UInt64 = 0

    public init(maxCachedDirectories: Int = 16) {
        self.maxCachedDirectories = max(1, maxCachedDirectories)
    }

    /// Lists non-hidden entries in `rawPath`, sorting directories first and capping at `maxItems`.
    /// Cached by `(normalizedPath, st_mtimespec, st_ino, maxItems)`.
    public func list(
        directory rawPath: String,
        maxItems: Int = DirectoryListingService.defaultMaxItems
    ) -> DirectoryListingResult {
        let normalized = PathUtils.normalize(PathUtils.expandTilde(rawPath))
        let clampedMax = max(0, maxItems)
        guard !normalized.isEmpty else {
            return .empty()
        }

        guard let signature = Self.readSignature(at: normalized) else {
            cache.removeValue(forKey: normalized)
            return .empty(directoryPath: normalized)
        }

        accessCounter &+= 1
        if var existing = cache[normalized],
           existing.signature == signature,
           existing.maxItems == clampedMax
        {
            existing.lastAccessCounter = accessCounter
            cache[normalized] = existing
            return existing.result
        }

        let url = URL(fileURLWithPath: normalized, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            cache.removeValue(forKey: normalized)
            return .empty(directoryPath: normalized)
        }

        let sorted: [DirectoryEntry] = urls.map { itemURL in
            let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return DirectoryEntry(
                name: itemURL.lastPathComponent,
                path: itemURL.path,
                isDirectory: isDir
            )
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let capped = Array(sorted.prefix(clampedMax))
        let result = DirectoryListingResult(
            directoryPath: normalized,
            entries: capped,
            totalCount: sorted.count,
            overflowCount: max(0, sorted.count - capped.count),
            modificationDate: signature.modificationDate
        )

        evictIfNeeded(excluding: normalized)
        cache[normalized] = CacheEntry(
            signature: signature,
            maxItems: clampedMax,
            result: result,
            lastAccessCounter: accessCounter
        )
        return result
    }

    public func invalidate(directory rawPath: String) {
        let normalized = PathUtils.normalize(PathUtils.expandTilde(rawPath))
        guard !normalized.isEmpty else { return }
        cache.removeValue(forKey: normalized)
    }

    public func invalidateAll() {
        cache.removeAll(keepingCapacity: false)
    }

    private func evictIfNeeded(excluding incomingKey: String) {
        guard cache[incomingKey] == nil, cache.count >= maxCachedDirectories else { return }
        if let oldest = cache.min(by: { $0.value.lastAccessCounter < $1.value.lastAccessCounter })?.key {
            cache.removeValue(forKey: oldest)
        }
    }

    private static func readSignature(at path: String) -> DirectorySignature? {
        var st = stat()
        guard Darwin.fstatat(AT_FDCWD, path, &st, 0) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return DirectorySignature(
            mtimeSeconds: Int(st.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int(st.st_mtimespec.tv_nsec),
            inode: UInt64(st.st_ino)
        )
    }
}

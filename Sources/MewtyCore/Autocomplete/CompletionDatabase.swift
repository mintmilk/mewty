import Foundation
import os

public extension Notification.Name {
    static let mewtyCompletionDatabaseDidUpdate = Notification.Name("dev.mewty.completionDatabaseDidUpdate")
}

public struct LearnedCommandEntry: Codable, Equatable, Sendable {
    public var command: String
    public var count: Int
    public var lastUsed: Date

    public init(command: String, count: Int = 1, lastUsed: Date = Date()) {
        self.command = command
        self.count = count
        self.lastUsed = lastUsed
    }
}

public struct CompletionDatabaseSnapshot: Codable, Equatable, Sendable {
    public var learnedCommands: [LearnedCommandEntry] = []
    public var pathCommands: [String] = []
    public var lastUpdatedAt: Date?

    public init(
        learnedCommands: [LearnedCommandEntry] = [],
        pathCommands: [String] = [],
        lastUpdatedAt: Date? = nil
    ) {
        self.learnedCommands = learnedCommands
        self.pathCommands = pathCommands
        self.lastUpdatedAt = lastUpdatedAt
    }
}

/// Serialized off-MainActor JSON persistence store for `CompletionDatabase`.
private actor CompletionPersistenceStore {
    private let logger = Logger(subsystem: "dev.mewty", category: "CompletionDatabase")

    func load(from url: URL) -> CompletionDatabaseSnapshot? {
        Self.loadSync(from: url, logger: logger)
    }

    func save(_ snapshot: CompletionDatabaseSnapshot, to url: URL) {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.error("Failed to save completion database at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    nonisolated static func loadSync(from url: URL, logger: Logger? = nil) -> CompletionDatabaseSnapshot? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(CompletionDatabaseSnapshot.self, from: data)
        } catch {
            let log = logger ?? Logger(subsystem: "dev.mewty", category: "CompletionDatabase")
            log.error("Failed to load completion database from \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

/// Centralized limits and timing constants for `CompletionDatabase` (file-scope to guarantee
/// nonisolated access under Swift 6 strict concurrency).
private enum CompletionDatabasePolicy {
    static let maxLearnedEntries = 2_500
    static let maxPathCommands = 5_000
    static let minCommandLength = 2
    static let maxCommandLength = 400
    static let maxAliasNameLength = 40
    static let maxHistoryReadBytes = 524_288
    static let staleIntervalSeconds: TimeInterval = 12 * 3_600
    static let saveDebounceNanoseconds: UInt64 = 1_500_000_000
}

/// On-device completion store powering Mewty's `On-device Learning`, `Skip Secrets`,
/// and `Completion Database (Update Now)` features without ever leaving the machine.
@MainActor
public final class CompletionDatabase {
    public static let shared = CompletionDatabase()

    private typealias Policy = CompletionDatabasePolicy

    private nonisolated static let shellBuiltins: [String] = [
        "alias", "bg", "cd", "clear", "echo", "env", "exit", "export",
        "fg", "history", "jobs", "kill", "open", "pbcopy", "pbpaste",
        "pwd", "set", "source", "type", "unalias", "unset", "which",
    ]

    private nonisolated static let nonExecutableExtensions: Set<String> = [
        "dylib", "so", "a", "la", "o", "pyc", "pyo", "pth",
        "txt", "md", "rst", "json", "yaml", "yml", "toml", "xml", "plist", "ini", "cfg", "conf",
        "h", "hpp", "c", "cc", "cpp", "m", "mm", "map", "log", "pdf", "png", "svg", "ico",
    ]

    private struct FoldedPathCommand {
        let folded: String
        let original: String
    }

    public let fileURL: URL
    public private(set) var snapshot: CompletionDatabaseSnapshot
    public private(set) var isUpdating: Bool = false

    private let persistenceStore = CompletionPersistenceStore()
    private var learnedByCommand: [String: Int] = [:]
    private var learnedLowercased: [String] = []
    private var sortedFoldedPathCommands: [FoldedPathCommand] = []
    private var pendingSaveTask: Task<Void, Never>?
    private var inFlightSaveTask: Task<Void, Never>?
    private var hasTriggeredBootstrap = false
    private var hasLoadedFromDisk: Bool
    private var clearGeneration: UInt64 = 0

    public init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/completions.json")
        self.fileURL = resolvedURL

        // For explicit isolated URLs (e.g. unit tests), synchronously load only when the file
        // already exists so reload assertions remain deterministic. For the default shared store,
        // defer disk I/O off `@MainActor` to `bootstrapIfNeeded()`.
        if fileURL != nil, let loaded = CompletionPersistenceStore.loadSync(from: resolvedURL) {
            self.snapshot = loaded
            self.hasLoadedFromDisk = true
        } else {
            self.snapshot = CompletionDatabaseSnapshot()
            self.hasLoadedFromDisk = (fileURL != nil)
        }
        rebuildLearnedIndex()
        rebuildPathIndex()
    }

    /// Automatically loads persisted completions off `@MainActor` and refreshes the local index
    /// once on startup when empty or stale (> 12 hours old).
    public func bootstrapIfNeeded() {
        let settings = MewtySettings.shared.values
        bootstrapIfNeeded(
            skipSecrets: settings.skipSecretsEnabled,
            includeHistory: settings.onDeviceLearningEnabled
        )
    }

    public func bootstrapIfNeeded(skipSecrets: Bool, includeHistory: Bool) {
        guard !hasTriggeredBootstrap, !isUpdating else { return }
        hasTriggeredBootstrap = true

        let url = fileURL
        let store = persistenceStore
        let needsDiskLoad = !hasLoadedFromDisk
        let loadGeneration = clearGeneration

        Task { [weak self] in
            if needsDiskLoad {
                let loaded = await store.load(from: url)
                guard let self else { return }
                self.hasLoadedFromDisk = true
                if let loaded, self.clearGeneration == loadGeneration {
                    self.mergeLoadedSnapshot(loaded)
                }
            }

            guard let self, !self.isUpdating else { return }
            let isEmpty = self.snapshot.pathCommands.isEmpty && self.snapshot.learnedCommands.isEmpty
            let isStale: Bool = {
                guard let updated = self.snapshot.lastUpdatedAt else { return true }
                return Date().timeIntervalSince(updated) > Policy.staleIntervalSeconds
            }()
            guard isEmpty || isStale else { return }

            await self.updateNow(
                skipSecrets: skipSecrets,
                includeHistory: includeHistory
            )
        }
    }

    public var statusSummary: String {
        if isUpdating {
            return "Indexing commands and local history…"
        }
        let cmdCount = snapshot.pathCommands.count
        let histCount = snapshot.learnedCommands.count
        guard cmdCount > 0 || histCount > 0 else {
            return "No data available yet"
        }
        var parts: [String] = []
        if cmdCount > 0 { parts.append("\(cmdCount) commands") }
        if histCount > 0 { parts.append("\(histCount) learned") }
        if let updated = snapshot.lastUpdatedAt {
            parts.append("Updated \(updated.formatted(date: .omitted, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }

    /// Records a shell command executed by the user using current `MewtySettings` preferences.
    @discardableResult
    public func recordCommand(_ rawCommand: String) -> Bool {
        let settings = MewtySettings.shared.values
        return recordCommand(
            rawCommand,
            onDeviceLearningEnabled: settings.onDeviceLearningEnabled,
            skipSecretsEnabled: settings.skipSecretsEnabled
        )
    }

    /// Records a shell command executed by the user, respecting explicit learning and secret flags.
    @discardableResult
    public func recordCommand(
        _ rawCommand: String,
        onDeviceLearningEnabled: Bool,
        skipSecretsEnabled: Bool
    ) -> Bool {
        guard onDeviceLearningEnabled else { return false }
        let cleaned = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= Policy.minCommandLength,
              cleaned.count <= Policy.maxCommandLength,
              !cleaned.contains("\n")
        else { return false }
        if skipSecretsEnabled && SecretFilter.containsSecret(cleaned) {
            return false
        }

        let now = Date()
        if let idx = learnedByCommand[cleaned], idx < snapshot.learnedCommands.count {
            snapshot.learnedCommands[idx].count += 1
            snapshot.learnedCommands[idx].lastUsed = now
        } else {
            snapshot.learnedCommands.append(LearnedCommandEntry(command: cleaned, count: 1, lastUsed: now))
            learnedByCommand[cleaned] = snapshot.learnedCommands.count - 1
            learnedLowercased.append(cleaned.lowercased())
            if snapshot.learnedCommands.count > Policy.maxLearnedEntries {
                pruneOldEntries()
            }
        }
        snapshot.lastUpdatedAt = now
        scheduleSave()
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)
        return true
    }

    /// Refreshes executables, aliases, and local history using current `MewtySettings` preferences.
    public func updateNow() async {
        let settings = MewtySettings.shared.values
        await updateNow(
            skipSecrets: settings.skipSecretsEnabled,
            includeHistory: settings.onDeviceLearningEnabled
        )
    }

    /// Scans `$PATH` executables, macOS developer tool paths, shell aliases, builtins,
    /// and local shell history off `@MainActor` (honoring `Skip Secrets`) and persists asynchronously.
    public func updateNow(
        skipSecrets: Bool,
        includeHistory: Bool,
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        histFileEnv: String? = nil
    ) async {
        guard !isUpdating else { return }
        isUpdating = true
        let startClearGeneration = clearGeneration
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)

        let effectiveHistFile: String? = {
            if let histFileEnv {
                return histFileEnv
            }
            let defaultHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
            if homeDirectory.standardizedFileURL == defaultHome {
                return ProcessInfo.processInfo.environment["HISTFILE"]
            }
            return nil
        }()

        let scanned = await Task.detached(priority: .utility) {
            let executables = Self.scanCommands(pathEnv: pathEnv, homeDirectory: homeDirectory)
            let history = includeHistory
                ? Self.scanShellHistory(
                    homeDirectory: homeDirectory,
                    skipSecrets: skipSecrets,
                    histFileEnv: effectiveHistFile
                )
                : []
            return (executables, history)
        }.value

        snapshot.pathCommands = scanned.0
        rebuildPathIndex()

        // Ignore in-flight history results if the user cleared history while scanning.
        if includeHistory && clearGeneration == startClearGeneration {
            for imported in scanned.1 {
                if let idx = learnedByCommand[imported.command], idx < snapshot.learnedCommands.count {
                    snapshot.learnedCommands[idx].count = max(snapshot.learnedCommands[idx].count, imported.count)
                    if imported.lastUsed > snapshot.learnedCommands[idx].lastUsed {
                        snapshot.learnedCommands[idx].lastUsed = imported.lastUsed
                    }
                } else {
                    snapshot.learnedCommands.append(imported)
                    learnedByCommand[imported.command] = snapshot.learnedCommands.count - 1
                    learnedLowercased.append(imported.command.lowercased())
                }
            }
        }

        // Purge any previously stored secrets whenever `skipSecrets` is active.
        if skipSecrets {
            let beforeCount = snapshot.learnedCommands.count
            snapshot.learnedCommands.removeAll { SecretFilter.containsSecret($0.command) }
            if snapshot.learnedCommands.count != beforeCount {
                rebuildLearnedIndex()
            }
        }

        if snapshot.learnedCommands.count > Policy.maxLearnedEntries {
            pruneOldEntries()
        }

        snapshot.lastUpdatedAt = Date()
        isUpdating = false
        await flush()
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)
    }

    public func clearLearnedHistory() {
        clearGeneration &+= 1
        snapshot.learnedCommands = []
        learnedByCommand = [:]
        learnedLowercased = []
        saveNow()
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)
    }

    /// Returns ranked learned commands matching the given prefix.
    /// Precomputes frecency scores once per match (Schwartzian transform) and uses cached
    /// lowercased keys to avoid per-keystroke allocations.
    public func matchingLearnedCommands(prefix: String, limit: Int = 8) -> [LearnedCommandEntry] {
        guard !prefix.isEmpty, limit > 0 else { return [] }
        let lower = prefix.lowercased()
        let now = Date().timeIntervalSince1970

        var scored: [(entry: LearnedCommandEntry, exactCase: Bool, score: Double)] = []
        let count = min(snapshot.learnedCommands.count, learnedLowercased.count)
        for idx in 0 ..< count {
            let entry = snapshot.learnedCommands[idx]
            guard entry.command.count > prefix.count,
                  learnedLowercased[idx].hasPrefix(lower)
            else { continue }
            let exactCase = entry.command.hasPrefix(prefix)
            let score = Self.frecencyScore(entry: entry, nowEpoch: now)
            scored.append((entry, exactCase, score))
        }

        scored.sort { lhs, rhs in
            if lhs.exactCase != rhs.exactCase { return lhs.exactCase }
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            return lhs.entry.lastUsed > rhs.entry.lastUsed
        }
        return scored.prefix(limit).map(\.entry)
    }

    nonisolated static func frecencyScore(entry: LearnedCommandEntry, nowEpoch: TimeInterval) -> Double {
        let ageHours = max(0, (nowEpoch - entry.lastUsed.timeIntervalSince1970) / 3_600.0)
        let recencyWeight: Double
        if ageHours < 1 {
            recencyWeight = 4.0
        } else if ageHours < 24 {
            recencyWeight = 2.5
        } else if ageHours < 24 * 7 {
            recencyWeight = 1.6
        } else if ageHours < 24 * 30 {
            recencyWeight = 1.1
        } else {
            recencyWeight = 0.7
        }
        return log2(Double(max(1, entry.count)) + 1.0) * recencyWeight + (1.0 / (1.0 + ageHours * 0.05))
    }

    /// Returns `$PATH` executable, alias, and shell builtin names matching the single-word prefix.
    /// Uses binary search on the pre-sorted UTF-8 folded index for O(log N + K) lookups.
    public func matchingPathCommands(prefix: String, limit: Int = 8) -> [String] {
        guard !prefix.isEmpty, limit > 0, !prefix.contains(" "), !prefix.contains("/") else { return [] }
        let lower = prefix.lowercased()
        let lowerBytes = Array(lower.utf8)
        let index = sortedFoldedPathCommands
        guard !index.isEmpty else { return [] }

        // Binary search for the first folded entry >= `lowerBytes` in UTF-8 lexicographical order.
        var lo = 0
        var hi = index.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if index[mid].folded.utf8.lexicographicallyPrecedes(lowerBytes) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        var exactCase: [String] = []
        var foldCase: [String] = []
        var cursor = lo
        while cursor < index.count {
            let item = index[cursor]
            guard item.folded.utf8.starts(with: lowerBytes) else { break }
            cursor += 1
            guard item.original.count > prefix.count else { continue }
            if item.original.hasPrefix(prefix) {
                exactCase.append(item.original)
            } else {
                foldCase.append(item.original)
            }
        }

        // Prefer shorter canonical names when alphabetical ties occur (e.g. `git` over `git-upload-pack`).
        exactCase.sort {
            if $0.count != $1.count { return $0.count < $1.count }
            return $0 < $1
        }
        foldCase.sort {
            if $0.count != $1.count { return $0.count < $1.count }
            return $0 < $1
        }

        if exactCase.count >= limit {
            return Array(exactCase.prefix(limit))
        }
        var combined = exactCase
        combined.append(contentsOf: foldCase.prefix(limit - combined.count))
        return combined
    }

    // MARK: - Persistence & Index Management

    private func mergeLoadedSnapshot(_ loaded: CompletionDatabaseSnapshot) {
        if snapshot.pathCommands.isEmpty && !loaded.pathCommands.isEmpty {
            snapshot.pathCommands = loaded.pathCommands
            rebuildPathIndex()
        }
        if !loaded.learnedCommands.isEmpty {
            for entry in loaded.learnedCommands {
                if let idx = learnedByCommand[entry.command], idx < snapshot.learnedCommands.count {
                    snapshot.learnedCommands[idx].count = max(snapshot.learnedCommands[idx].count, entry.count)
                    if entry.lastUsed > snapshot.learnedCommands[idx].lastUsed {
                        snapshot.learnedCommands[idx].lastUsed = entry.lastUsed
                    }
                } else {
                    snapshot.learnedCommands.append(entry)
                    learnedByCommand[entry.command] = snapshot.learnedCommands.count - 1
                    learnedLowercased.append(entry.command.lowercased())
                }
            }
            if snapshot.learnedCommands.count > Policy.maxLearnedEntries {
                pruneOldEntries()
            }
        }
        if snapshot.lastUpdatedAt == nil {
            snapshot.lastUpdatedAt = loaded.lastUpdatedAt
        }
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)
    }

    private func rebuildLearnedIndex() {
        learnedByCommand = Dictionary(minimumCapacity: snapshot.learnedCommands.count)
        learnedLowercased = []
        learnedLowercased.reserveCapacity(snapshot.learnedCommands.count)
        for (idx, entry) in snapshot.learnedCommands.enumerated() {
            learnedByCommand[entry.command] = idx
            learnedLowercased.append(entry.command.lowercased())
        }
    }

    private func rebuildPathIndex() {
        var folded: [FoldedPathCommand] = []
        folded.reserveCapacity(snapshot.pathCommands.count)
        for cmd in snapshot.pathCommands {
            folded.append(FoldedPathCommand(folded: cmd.lowercased(), original: cmd))
        }
        folded.sort { lhs, rhs in
            if lhs.folded != rhs.folded {
                return lhs.folded.utf8.lexicographicallyPrecedes(rhs.folded.utf8)
            }
            return lhs.original < rhs.original
        }
        sortedFoldedPathCommands = folded
    }

    private func pruneOldEntries() {
        let now = Date().timeIntervalSince1970
        let scored = snapshot.learnedCommands.map { entry in
            (entry: entry, score: Self.frecencyScore(entry: entry, nowEpoch: now))
        }
        let sorted = scored.sorted { $0.score > $1.score }
        snapshot.learnedCommands = sorted.prefix(Policy.maxLearnedEntries).map(\.entry)
        rebuildLearnedIndex()
    }

    private func scheduleSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Policy.saveDebounceNanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.saveNow()
        }
    }

    /// Cancels any pending debounced write and schedules an immediate serialized async write
    /// off `@MainActor`.
    public func saveNow() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        enqueueSave()
    }

    /// Cancels any pending debounced write, persists the latest snapshot off `@MainActor`,
    /// and awaits completion.
    public func flush() async {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        let task = enqueueSave()
        await task.value
    }

    @discardableResult
    private func enqueueSave() -> Task<Void, Never> {
        let snapshotCopy = snapshot
        let url = fileURL
        let store = persistenceStore
        let previous = inFlightSaveTask
        let task = Task {
            _ = await previous?.value
            await store.save(snapshotCopy, to: url)
        }
        inFlightSaveTask = task
        return task
    }

    // MARK: - Command, Alias & History Scanning

    /// Scans `$PATH` executables, standard system/Homebrew bin directories (prioritized before
    /// bulk conda/venv dirs), shell builtins, and shell aliases.
    nonisolated static func scanCommands(pathEnv: String?, homeDirectory: URL) -> [String] {
        var unique = Set<String>(shellBuiltins)
        let fm = FileManager.default
        let homePath = PathUtils.normalize(homeDirectory.path)

        var normalPathDirs: [String] = []
        var bulkEnvDirs: [String] = []
        if let pathEnv, !pathEnv.isEmpty {
            for rawDir in pathEnv.split(separator: ":") {
                let dir = PathUtils.normalize(String(rawDir))
                guard !dir.isEmpty else { continue }
                if isBulkEnvironmentDirectory(dir) {
                    bulkEnvDirs.append(dir)
                } else {
                    normalPathDirs.append(dir)
                }
            }
        }

        // Standard macOS system & Homebrew bins are scanned BEFORE bulk conda/venv directories
        // so core CLI tools are never starved out of `Policy.maxPathCommands`.
        let prioritySystemDirs = [
            "/usr/bin",
            "/bin",
            "/usr/local/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
        ]
        let userDevDirs = [
            "\(homePath)/.local/bin",
            "\(homePath)/.cargo/bin",
            "\(homePath)/go/bin",
        ]
        let fallbackBulkDirs = [
            "\(homePath)/.pixi/bin",
            "\(homePath)/miniconda3/bin",
            "\(homePath)/anaconda3/bin",
        ]

        let orderedDirs = normalPathDirs + prioritySystemDirs + userDevDirs + bulkEnvDirs + fallbackBulkDirs
        var seenDirs = Set<String>()
        for dir in orderedDirs where !dir.isEmpty && seenDirs.insert(dir).inserted {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items where !name.hasPrefix(".") {
                if unique.contains(name) { continue }
                if isExecutableCommand(named: name, inDirectory: dir, fileManager: fm) {
                    unique.insert(name)
                    if unique.count >= Policy.maxPathCommands { break }
                }
            }
            if unique.count >= Policy.maxPathCommands { break }
        }

        for aliasName in scanShellAliases(homeDirectory: homeDirectory) {
            unique.insert(aliasName)
        }

        return unique.sorted()
    }

    private nonisolated static func isBulkEnvironmentDirectory(_ dir: String) -> Bool {
        let lower = dir.lowercased()
        return lower.contains("conda")
            || lower.contains("mamba")
            || lower.contains("/venv/")
            || lower.contains("/.venv/")
            || lower.contains("virtualenv")
            || lower.contains("/.pixi/")
    }

    private nonisolated static func isExecutableCommand(
        named name: String,
        inDirectory dir: String,
        fileManager fm: FileManager
    ) -> Bool {
        // Reject known non-executable extensions (including `.dylib` which often has +x on macOS).
        if let dotIdx = name.lastIndex(of: "."), dotIdx > name.startIndex {
            let ext = name[name.index(after: dotIdx)...].lowercased()
            if nonExecutableExtensions.contains(ext) {
                return false
            }
        }

        let fullPath = (dir as NSString).appendingPathComponent(name)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }

        if fm.isExecutableFile(atPath: fullPath) {
            return true
        }

        // Fallback for scripts with a valid `#!` shebang that lack the execute permission bit.
        guard let handle = FileHandle(forReadingAtPath: fullPath) else { return false }
        defer { try? handle.close() }
        if let header = try? handle.read(upToCount: 2), header.count == 2 {
            return header.first == 0x23 && header.last == 0x21 // "#!"
        }
        return false
    }

    /// Parses shell alias names from rc files, stripping option flags (`-g`, `-s`, `--`) at
    /// token boundaries before `=` so names like `gs`, `g`, `grep`, `rg`, `log` are preserved intact.
    nonisolated static func scanShellAliases(homeDirectory: URL) -> [String] {
        let files = [".zshrc", ".zprofile", ".zsh_aliases", ".bashrc", ".bash_profile"]
        var aliases: [String] = []
        let quoteChars = CharacterSet(charactersIn: "'\"")

        for filename in files {
            let url = homeDirectory.appendingPathComponent(filename)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("#") else { continue }
                let afterAlias: Substring
                if line.hasPrefix("alias ") {
                    afterAlias = line.dropFirst("alias ".count)
                } else if line.hasPrefix("alias\t") {
                    afterAlias = line.dropFirst("alias\t".count)
                } else {
                    continue
                }

                let rest = afterAlias.trimmingCharacters(in: .whitespaces)
                guard let eq = rest.firstIndex(of: "=") else { continue }

                let lhsTokens = rest[..<eq].split(whereSeparator: \.isWhitespace).map(String.init)
                var tokenIdx = 0
                while tokenIdx < lhsTokens.count {
                    let tok = lhsTokens[tokenIdx]
                    if tok == "--" {
                        tokenIdx += 1
                        break
                    }
                    if tok.hasPrefix("-"), tok.count >= 2,
                       tok.dropFirst().allSatisfy({ "gsLrmp".contains($0) })
                    {
                        tokenIdx += 1
                        continue
                    }
                    break
                }

                guard tokenIdx == lhsTokens.count - 1 else { continue }
                let name = lhsTokens[tokenIdx]
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: quoteChars)
                if !name.isEmpty, !name.contains(" "), name.count <= Policy.maxAliasNameLength {
                    aliases.append(name)
                }
            }
        }
        return aliases
    }

    nonisolated static func scanShellHistory(
        homeDirectory: URL,
        skipSecrets: Bool,
        histFileEnv: String? = nil
    ) -> [LearnedCommandEntry] {
        var candidates: [(url: URL, isZshFormat: Bool)] = []
        var seenPaths = Set<String>()

        func addCandidate(_ url: URL, isZshFormat: Bool) {
            let key = url.standardizedFileURL.path
            guard seenPaths.insert(key).inserted else { return }
            candidates.append((url, isZshFormat))
        }

        if let histFileEnv, !histFileEnv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = PathUtils.expandTilde(histFileEnv, homeDirectory: homeDirectory)
            let url = URL(fileURLWithPath: expanded)
            let isBash = url.lastPathComponent.lowercased().contains("bash")
            addCandidate(url, isZshFormat: !isBash)
        }
        addCandidate(homeDirectory.appendingPathComponent(".zsh_history"), isZshFormat: true)
        addCandidate(homeDirectory.appendingPathComponent(".bash_history"), isZshFormat: false)

        var stats: [String: (count: Int, lastUsed: Date)] = [:]
        let fallbackBase = Date().addingTimeInterval(-86_400)
        var lineOrdinal: Double = 0

        for candidate in candidates {
            guard let data = try? Data(contentsOf: candidate.url), !data.isEmpty else { continue }

            // Tail the last 512KB; if truncated, skip past the first newline byte (`0x0A`) so we
            // never parse a bisected UTF-8 sequence or strip a secret's prefix.
            var slice: Data
            if data.count > Policy.maxHistoryReadBytes {
                let tail = data.suffix(Policy.maxHistoryReadBytes)
                if let newlineIdx = tail.firstIndex(of: 0x0A) {
                    let afterNewline = tail.index(after: newlineIdx)
                    slice = afterNewline < tail.endIndex ? Data(tail[afterNewline...]) : Data()
                } else {
                    slice = Data()
                }
            } else {
                slice = data
            }
            guard !slice.isEmpty else { continue }

            // Un-metafy zsh history bytes (`0x83` followed by `byte ^ 0x20`) before UTF-8 decoding.
            if candidate.isZshFormat {
                slice = unmetafyZshBytes(slice)
            }

            let text = String(decoding: slice, as: UTF8.self)
            let logicalLines = joinContinuationLines(in: text)

            for logicalLine in logicalLines {
                lineOrdinal += 1
                let parsed = parseHistoryEntry(logicalLine)
                let line = parsed.command
                guard line.count >= Policy.minCommandLength,
                      line.count <= Policy.maxCommandLength
                else { continue }
                if skipSecrets && SecretFilter.containsSecret(line) { continue }

                let timestamp = parsed.timestamp ?? fallbackBase.addingTimeInterval(lineOrdinal * 0.01)
                if var existing = stats[line] {
                    existing.count += 1
                    if timestamp > existing.lastUsed {
                        existing.lastUsed = timestamp
                    }
                    stats[line] = existing
                } else {
                    stats[line] = (1, timestamp)
                }
            }
        }

        let now = Date().timeIntervalSince1970
        let scored = stats.map { key, value -> (entry: LearnedCommandEntry, score: Double) in
            let entry = LearnedCommandEntry(command: key, count: value.count, lastUsed: value.lastUsed)
            return (entry, Self.frecencyScore(entry: entry, nowEpoch: now))
        }
        return scored
            .sorted { $0.score > $1.score }
            .prefix(Policy.maxLearnedEntries)
            .map(\.entry)
    }

    /// Decodes zsh metafied bytes (`0x83` followed by `byte ^ 0x20`) prior to UTF-8 decoding.
    nonisolated static func unmetafyZshBytes(_ data: Data) -> Data {
        guard data.contains(0x83) else { return data }
        var output = Data()
        output.reserveCapacity(data.count)
        var idx = data.startIndex
        while idx < data.endIndex {
            let byte = data[idx]
            if byte == 0x83 {
                let next = data.index(after: idx)
                if next < data.endIndex {
                    output.append(data[next] ^ 0x20)
                    idx = data.index(after: next)
                    continue
                }
            }
            output.append(byte)
            idx = data.index(after: idx)
        }
        return output
    }

    /// Joins shell history lines terminated by an unescaped trailing `\` continuation marker.
    nonisolated static func joinContinuationLines(in text: String) -> [String] {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var logicalLines: [String] = []
        logicalLines.reserveCapacity(rawLines.count)

        var accumulator: String?
        for raw in rawLines {
            var line = String(raw)
            if line.hasSuffix("\r") {
                line.removeLast()
            }

            let isContinuation = hasUnescapedTrailingBackslash(line)
            if isContinuation {
                line.removeLast()
            }

            if var current = accumulator {
                let trimmedNext = line.drop(while: \.isWhitespace)
                if !trimmedNext.isEmpty {
                    if current.last?.isWhitespace == true || current.hasSuffix("=") {
                        current.append(contentsOf: trimmedNext)
                    } else if !current.isEmpty {
                        current.append(" ")
                        current.append(contentsOf: trimmedNext)
                    } else {
                        current.append(contentsOf: trimmedNext)
                    }
                }
                if isContinuation {
                    accumulator = current
                } else {
                    logicalLines.append(current)
                    accumulator = nil
                }
            } else if isContinuation {
                accumulator = line
            } else if !line.isEmpty {
                logicalLines.append(line)
            }
        }

        if let trailing = accumulator, !trailing.isEmpty {
            logicalLines.append(trailing)
        }
        return logicalLines
    }

    private nonisolated static func hasUnescapedTrailingBackslash(_ line: String) -> Bool {
        var count = 0
        var idx = line.endIndex
        while idx > line.startIndex {
            idx = line.index(before: idx)
            if line[idx] == "\\" {
                count += 1
            } else {
                break
            }
        }
        return count % 2 == 1
    }

    /// Parses zsh extended history line `: 1700000000:0;command` (returning timestamp + command)
    /// or plain history line.
    nonisolated static func parseHistoryEntry(_ raw: String) -> (command: String, timestamp: Date?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(": "), let semi = trimmed.firstIndex(of: ";") {
            let meta = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2) ..< semi]
            let epochStr = meta.split(separator: ":").first.map(String.init) ?? ""
            let timestamp = TimeInterval(epochStr).map { Date(timeIntervalSince1970: $0) }
            let cmd = String(trimmed[trimmed.index(after: semi)...]).trimmingCharacters(in: .whitespaces)
            return (cmd, timestamp)
        }
        return (trimmed, nil)
    }
}

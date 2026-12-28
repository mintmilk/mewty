import Foundation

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

/// On-device completion store powering Otty's `On-device Learning`, `Skip Secrets`,
/// and `Completion Database (Update Now)` features without ever leaving the machine.
@MainActor
public final class CompletionDatabase {
    public static let shared = CompletionDatabase()

    private nonisolated static let maxLearnedEntries = 2_500
    private nonisolated static let maxPathCommands = 5_000
    private nonisolated static let shellBuiltins: [String] = [
        "alias", "bg", "cd", "clear", "echo", "env", "exit", "export",
        "fg", "history", "jobs", "kill", "open", "pbcopy", "pbpaste",
        "pwd", "set", "source", "type", "unalias", "unset", "which",
    ]

    public let fileURL: URL
    public private(set) var snapshot: CompletionDatabaseSnapshot
    public private(set) var isUpdating: Bool = false

    private var learnedByCommand: [String: Int] = [:]
    private var pendingSaveTask: Task<Void, Never>?
    private var hasTriggeredBootstrap = false

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mewty/completions.json")
        self.snapshot = Self.load(from: self.fileURL) ?? CompletionDatabaseSnapshot()
        rebuildIndex()
    }

    /// Automatically populates the local completion index once on startup when empty or stale
    /// (> 12 hours old) so grey inline ghost suggestions work immediately out of the box.
    public func bootstrapIfNeeded() {
        guard !hasTriggeredBootstrap, !isUpdating else { return }
        hasTriggeredBootstrap = true

        let isEmpty = snapshot.pathCommands.isEmpty && snapshot.learnedCommands.isEmpty
        let isStale: Bool = {
            guard let updated = snapshot.lastUpdatedAt else { return true }
            return Date().timeIntervalSince(updated) > 12 * 3600
        }()
        guard isEmpty || isStale else { return }

        let settings = MewtySettings.shared.values
        Task { [weak self] in
            await self?.updateNow(
                skipSecrets: settings.skipSecretsEnabled,
                includeHistory: settings.onDeviceLearningEnabled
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
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            parts.append("Updated \(fmt.string(from: updated))")
        }
        return parts.joined(separator: " · ")
    }

    /// Records a shell command executed by the user, respecting `On-device Learning`
    /// and `Skip Secrets`.
    @discardableResult
    public func recordCommand(
        _ rawCommand: String,
        onDeviceLearningEnabled: Bool = MewtySettings.shared.values.onDeviceLearningEnabled,
        skipSecretsEnabled: Bool = MewtySettings.shared.values.skipSecretsEnabled
    ) -> Bool {
        guard onDeviceLearningEnabled else { return false }
        let cleaned = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2, cleaned.count <= 400, !cleaned.contains("\n") else { return false }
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
            if snapshot.learnedCommands.count > Self.maxLearnedEntries {
                pruneOldEntries()
            }
        }
        snapshot.lastUpdatedAt = now
        scheduleSave()
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)
        return true
    }

    /// Scans `$PATH` executables, macOS developer tool paths, shell aliases, builtins,
    /// and local `~/.zsh_history` / `~/.bash_history` off the main thread (honoring `Skip Secrets`)
    /// and persists `~/.config/mewty/completions.json`.
    public func updateNow(
        skipSecrets: Bool = MewtySettings.shared.values.skipSecretsEnabled,
        includeHistory: Bool = MewtySettings.shared.values.onDeviceLearningEnabled,
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async {
        guard !isUpdating else { return }
        isUpdating = true
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)

        let scanned = await Task.detached(priority: .utility) {
            let executables = Self.scanCommands(pathEnv: pathEnv, homeDirectory: homeDirectory)
            let history = includeHistory
                ? Self.scanShellHistory(homeDirectory: homeDirectory, skipSecrets: skipSecrets)
                : []
            return (executables, history)
        }.value

        snapshot.pathCommands = scanned.0
        if includeHistory {
            for imported in scanned.1 {
                if let idx = learnedByCommand[imported.command], idx < snapshot.learnedCommands.count {
                    snapshot.learnedCommands[idx].count = max(snapshot.learnedCommands[idx].count, imported.count)
                    if imported.lastUsed > snapshot.learnedCommands[idx].lastUsed {
                        snapshot.learnedCommands[idx].lastUsed = imported.lastUsed
                    }
                } else {
                    snapshot.learnedCommands.append(imported)
                    learnedByCommand[imported.command] = snapshot.learnedCommands.count - 1
                }
            }
            if snapshot.learnedCommands.count > Self.maxLearnedEntries {
                pruneOldEntries()
            }
        }
        snapshot.lastUpdatedAt = Date()
        isUpdating = false
        saveNow()
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)
    }

    public func clearLearnedHistory() {
        snapshot.learnedCommands = []
        learnedByCommand = [:]
        saveNow()
        NotificationCenter.default.post(name: .mewtyCompletionDatabaseDidUpdate, object: self)
    }

    /// Returns ranked learned commands matching the given prefix.
    /// Balances recency and frequency (frecency) so recently run commands surface first,
    /// matching zsh-autosuggestions / Fish / Otty inline feel.
    public func matchingLearnedCommands(prefix: String, limit: Int = 8) -> [LearnedCommandEntry] {
        guard !prefix.isEmpty else { return [] }
        let lower = prefix.lowercased()
        let now = Date().timeIntervalSince1970

        let matches = snapshot.learnedCommands.filter { entry in
            entry.command.count > prefix.count && entry.command.lowercased().hasPrefix(lower)
        }
        let sorted = matches.sorted { lhs, rhs in
            let lExactCase = lhs.command.hasPrefix(prefix)
            let rExactCase = rhs.command.hasPrefix(prefix)
            if lExactCase != rExactCase { return lExactCase }

            let lScore = Self.frecencyScore(entry: lhs, nowEpoch: now)
            let rScore = Self.frecencyScore(entry: rhs, nowEpoch: now)
            if abs(lScore - rScore) > 0.001 {
                return lScore > rScore
            }
            return lhs.lastUsed > rhs.lastUsed
        }
        return Array(sorted.prefix(limit))
    }

    private nonisolated static func frecencyScore(entry: LearnedCommandEntry, nowEpoch: TimeInterval) -> Double {
        let ageHours = max(0, (nowEpoch - entry.lastUsed.timeIntervalSince1970) / 3600.0)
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
    public func matchingPathCommands(prefix: String, limit: Int = 8) -> [String] {
        guard !prefix.isEmpty, !prefix.contains(" "), !prefix.contains("/") else { return [] }
        let lower = prefix.lowercased()
        var exactCase: [String] = []
        var foldCase: [String] = []

        for cmd in snapshot.pathCommands {
            guard cmd.count > prefix.count else { continue }
            if cmd.hasPrefix(prefix) {
                exactCase.append(cmd)
            } else if cmd.lowercased().hasPrefix(lower) {
                foldCase.append(cmd)
            }
        }
        // Prefer shorter canonical names when alphabetical ties occur (e.g. `git` over `git-upload-pack`)
        let combined = exactCase.sorted {
            if $0.count != $1.count { return $0.count < $1.count }
            return $0 < $1
        } + foldCase.sorted {
            if $0.count != $1.count { return $0.count < $1.count }
            return $0 < $1
        }
        return Array(combined.prefix(limit))
    }

    // MARK: - Persistence & Scanning Helpers

    private func rebuildIndex() {
        learnedByCommand = [:]
        for (idx, entry) in snapshot.learnedCommands.enumerated() {
            learnedByCommand[entry.command] = idx
        }
    }

    private func pruneOldEntries() {
        let now = Date().timeIntervalSince1970
        snapshot.learnedCommands.sort { lhs, rhs in
            Self.frecencyScore(entry: lhs, nowEpoch: now) > Self.frecencyScore(entry: rhs, nowEpoch: now)
        }
        if snapshot.learnedCommands.count > Self.maxLearnedEntries {
            snapshot.learnedCommands = Array(snapshot.learnedCommands.prefix(Self.maxLearnedEntries))
        }
        rebuildIndex()
    }

    private func scheduleSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.saveNow()
        }
    }

    public func saveNow() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private static func load(from url: URL) -> CompletionDatabaseSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CompletionDatabaseSnapshot.self, from: data)
    }

    /// Scans `$PATH` plus standard macOS GUI-app missing user bin directories, shell builtins,
    /// and shell aliases (`alias foo=...` in `~/.zshrc` / `~/.bashrc`).
    nonisolated static func scanCommands(pathEnv: String?, homeDirectory: URL) -> [String] {
        var unique = Set<String>(shellBuiltins)
        let fm = FileManager.default

        var dirs: [String] = []
        if let pathEnv, !pathEnv.isEmpty {
            dirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init))
        }

        // GUI `.app` bundles launched via Finder/open only inherit `/usr/bin:/bin:...`, so
        // always include standard Homebrew & user developer tool directories.
        let homePath = homeDirectory.path
        let standardMacDirs = [
            "\(homePath)/.local/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(homePath)/.cargo/bin",
            "\(homePath)/go/bin",
            "\(homePath)/.pixi/bin",
            "\(homePath)/miniconda3/bin",
            "\(homePath)/anaconda3/bin",
            "/usr/bin",
            "/bin",
        ]
        var seenDirs = Set<String>()
        for dir in dirs + standardMacDirs where !dir.isEmpty && seenDirs.insert(dir).inserted {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items where !name.hasPrefix(".") {
                unique.insert(name)
                if unique.count >= maxPathCommands { break }
            }
            if unique.count >= maxPathCommands { break }
        }

        for aliasName in scanShellAliases(homeDirectory: homeDirectory) {
            unique.insert(aliasName)
        }

        return unique.sorted()
    }

    nonisolated static func scanPATHExecutables(pathEnv: String?) -> [String] {
        scanCommands(pathEnv: pathEnv, homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
    }

    nonisolated static func scanShellAliases(homeDirectory: URL) -> [String] {
        let files = [".zshrc", ".zprofile", ".zsh_aliases", ".bashrc", ".bash_profile"]
        var aliases: [String] = []

        for filename in files {
            let url = homeDirectory.appendingPathComponent(filename)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("alias ") else { continue }
                let rest = line.dropFirst("alias ".count).trimmingCharacters(in: .whitespaces)
                guard let eq = rest.firstIndex(of: "=") else { continue }
                let name = String(rest[..<eq])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " '\"-g"))
                if !name.isEmpty && !name.contains(" ") && name.count <= 40 {
                    aliases.append(name)
                }
            }
        }
        return aliases
    }

    nonisolated static func scanShellHistory(
        homeDirectory: URL,
        skipSecrets: Bool
    ) -> [LearnedCommandEntry] {
        let candidates = [
            homeDirectory.appendingPathComponent(".zsh_history"),
            homeDirectory.appendingPathComponent(".bash_history"),
        ]

        var stats: [String: (count: Int, lastUsed: Date)] = [:]
        let fallbackBase = Date().addingTimeInterval(-86_400)
        var lineOrdinal: Double = 0

        for url in candidates {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            // Tail last 512KB so huge history files stay fast and memory-light.
            let slice = data.count > 524_288 ? data.suffix(524_288) : data
            let text = String(decoding: slice, as: UTF8.self)
            for rawLine in text.split(whereSeparator: \.isNewline) {
                lineOrdinal += 1
                let parsed = parseHistoryEntry(String(rawLine))
                let line = parsed.command
                guard line.count >= 2, line.count <= 260 else { continue }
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
        let entries = stats.map { LearnedCommandEntry(command: $0.key, count: $0.value.count, lastUsed: $0.value.lastUsed) }
        return entries
            .sorted { lhs, rhs in
                Self.frecencyScore(entry: lhs, nowEpoch: now) > Self.frecencyScore(entry: rhs, nowEpoch: now)
            }
            .prefix(maxLearnedEntries)
            .map { $0 }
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

    /// Strips zsh extended history prefix `: 1700000000:0;command`.
    nonisolated static func parseHistoryLine(_ raw: String) -> String {
        parseHistoryEntry(raw).command
    }
}

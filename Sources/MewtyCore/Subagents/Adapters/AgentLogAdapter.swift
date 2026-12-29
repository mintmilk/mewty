import Foundation

/// Normalized incremental subagent update emitted by any `AgentLogAdapter` / `AgentSessionParser`.
public struct SubagentUpdate: Equatable, Sendable {
    public let id: String
    public let aliasIDs: [String]
    public let parentID: String?
    public let name: String?
    public let task: String?
    public let activity: String?
    public let status: AgentStatus?
    public let isFinished: Bool?
    public let isError: Bool
    public let transcriptPath: String?
    public var isProvisional: Bool
    public let timestamp: Date

    public init(
        id: String,
        aliasIDs: [String] = [],
        parentID: String? = nil,
        name: String? = nil,
        task: String? = nil,
        activity: String? = nil,
        status: AgentStatus? = nil,
        isFinished: Bool? = nil,
        isError: Bool = false,
        transcriptPath: String? = nil,
        isProvisional: Bool = false,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.aliasIDs = aliasIDs
        self.parentID = parentID
        self.name = name
        self.task = task
        self.activity = activity
        self.status = status
        self.isFinished = isFinished
        self.isError = isError
        self.transcriptPath = transcriptPath
        self.isProvisional = isProvisional
        self.timestamp = timestamp
    }

    public static func started(
        id: String,
        aliasIDs: [String] = [],
        parentID: String? = nil,
        name: String? = nil,
        task: String? = nil,
        activity: String? = nil,
        transcriptPath: String? = nil,
        isProvisional: Bool = false,
        timestamp: Date = Date()
    ) -> SubagentUpdate {
        SubagentUpdate(
            id: id,
            aliasIDs: aliasIDs,
            parentID: parentID,
            name: name,
            task: task,
            activity: activity,
            status: .running,
            isFinished: false,
            isError: false,
            transcriptPath: transcriptPath,
            isProvisional: isProvisional,
            timestamp: timestamp
        )
    }

    public static func activity(
        id: String,
        aliasIDs: [String] = [],
        parentID: String? = nil,
        name: String? = nil,
        task: String? = nil,
        activity: String? = nil,
        transcriptPath: String? = nil,
        timestamp: Date = Date()
    ) -> SubagentUpdate {
        SubagentUpdate(
            id: id,
            aliasIDs: aliasIDs,
            parentID: parentID,
            name: name,
            task: task,
            activity: activity,
            status: .running,
            isFinished: false,
            isError: false,
            transcriptPath: transcriptPath,
            isProvisional: false,
            timestamp: timestamp
        )
    }

    public static func waitingInput(
        id: String,
        aliasIDs: [String] = [],
        parentID: String? = nil,
        name: String? = nil,
        task: String? = nil,
        activity: String? = "Waiting for input",
        transcriptPath: String? = nil,
        timestamp: Date = Date()
    ) -> SubagentUpdate {
        SubagentUpdate(
            id: id,
            aliasIDs: aliasIDs,
            parentID: parentID,
            name: name,
            task: task,
            activity: activity,
            status: .waitingInput,
            isFinished: false,
            isError: false,
            transcriptPath: transcriptPath,
            isProvisional: false,
            timestamp: timestamp
        )
    }

    public static func finished(
        id: String,
        aliasIDs: [String] = [],
        parentID: String? = nil,
        name: String? = nil,
        task: String? = nil,
        activity: String? = nil,
        isError: Bool = false,
        transcriptPath: String? = nil,
        timestamp: Date = Date()
    ) -> SubagentUpdate {
        SubagentUpdate(
            id: id,
            aliasIDs: aliasIDs,
            parentID: parentID,
            name: name,
            task: task,
            activity: activity,
            status: .idle,
            isFinished: true,
            isError: isError,
            transcriptPath: transcriptPath,
            isProvisional: false,
            timestamp: timestamp
        )
    }
}

/// Agent-agnostic incremental stream event produced from a single JSONL line or metadata file.
public enum LogStreamEvent: Equatable, Sendable {
    case sessionStatus(AgentStatus)
    case sessionTitle(String)
    case subagentUpsert(SubagentUpdate)
    case subagentMarkAllFinished(Date)
    case userPrompt(PromptHistoryEntry)
}

/// Shared parameter bundle passed to `AgentLogAdapter.discoverLatestTranscript(context:)`.
public struct TranscriptDiscoveryContext: Equatable, Sendable {
    public var workingDirectory: String
    public var sessionID: String?
    public var claudeConfigDir: String?
    public var codexHomeDir: String?
    public var homeDirectory: URL
    /// Canonical transcript paths already claimed by other open tabs — discovery must never claim these.
    public var excludedTranscriptPaths: Set<String>
    /// When non-nil (e.g. `agentStartTime - 3s` for a freshly launched non-resumed agent),
    /// only transcripts modified on or after this timestamp may be matched.
    public var minimumModificationDate: Date?
    /// When non-nil (e.g. `agentStartTime - 3s` for a freshly launched non-resumed agent),
    /// only transcripts *created* (macOS APFS `creationDate` / `st_birthtime`) on or after
    /// this timestamp may be matched — preventing a fresh tab from hijacking an older external
    /// session in the same workspace that happens to be actively writing right now.
    public var minimumCreationDate: Date?
    /// `true` when attaching to an explicitly resumed session (`--resume`, `/resume`, etc.).
    public var isResuming: Bool

    public init(
        workingDirectory: String,
        sessionID: String? = nil,
        claudeConfigDir: String? = nil,
        codexHomeDir: String? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        excludedTranscriptPaths: Set<String> = [],
        minimumModificationDate: Date? = nil,
        minimumCreationDate: Date? = nil,
        isResuming: Bool = false
    ) {
        self.workingDirectory = workingDirectory
        self.sessionID = sessionID
        self.claudeConfigDir = claudeConfigDir
        self.codexHomeDir = codexHomeDir
        self.homeDirectory = homeDirectory
        self.excludedTranscriptPaths = excludedTranscriptPaths
        self.minimumModificationDate = minimumModificationDate
        self.minimumCreationDate = minimumCreationDate
        self.isResuming = isResuming
    }
}

/// Stateful per-session parser owning private correlation state for one main session transcript.
/// Instances are confined to the caller's serial parsing queue (e.g. `SubagentTracker`'s `ioQueue`).
public protocol AgentSessionParser: AnyObject, Sendable {
    var agentKind: AgentKind { get }
    var mainTranscriptPath: String { get }

    /// Parses one complete JSONL line from the main agent session transcript in a single pass.
    /// When `extractPrompts` is `true`, user prompt events (`.userPrompt`) are emitted from the
    /// same parsed JSON object without double `JSONSerialization`.
    func parseMainTranscriptLine(_ line: String, extractPrompts: Bool) -> [LogStreamEvent]
}

public extension AgentSessionParser {
    func parseMainTranscriptLine(_ line: String) -> [LogStreamEvent] {
        parseMainTranscriptLine(line, extractPrompts: false)
    }
}

/// Pluggable JSONL log adapter protocol for Coding Agents (`claude`, `agy`, `codex`, `pi`).
public protocol AgentLogAdapter: Sendable {
    var agentKind: AgentKind { get }

    /// Creates a fresh stateful per-session parser for one main transcript stream.
    func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser

    /// Parses one complete JSONL line from a child subagent transcript file.
    func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent]

    /// Best-effort 1-shot transcript discovery for an active tab when Hooks did not provide `transcript_path`.
    func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL?

    /// Optional out-of-band session title lookup for agents that persist conversation/thread titles
    /// in a sidecar database or index (e.g. Agy `conversation_summaries.db`, Codex `session_index.jsonl`)
    /// rather than emitting OSC 0/2 window titles. Always invoked off-MainActor.
    func readSessionTitle(forMainTranscriptPath mainPath: String) -> String?

    /// Optional file paths watched via `kqueue` for live out-of-band title updates.
    func sessionTitleWatchPaths(forMainTranscriptPath mainPath: String) -> [String]
}

public extension AgentLogAdapter {
    func readSessionTitle(forMainTranscriptPath _: String) -> String? {
        nil
    }

    func sessionTitleWatchPaths(forMainTranscriptPath _: String) -> [String] {
        []
    }
}

/// Optional extension protocol for agents that store child subagent transcripts and sidecar
/// metadata files in a dedicated directory (e.g. Claude Code's `<session-id>/subagents/`).
public protocol SubagentDirectoryAdapter: AgentLogAdapter {
    /// Directory where child subagent transcripts appear (watched via kqueue).
    func subagentsDirectory(forMainTranscriptPath mainPath: String) -> String?

    /// Returns true if a filename inside `subagentsDirectory` is relevant to this adapter.
    func isRelevantSubagentFile(_ fileName: String) -> Bool

    /// Extracts canonical subagent ID from a filename inside `subagentsDirectory`.
    func subagentID(forSubagentFileName fileName: String) -> String?

    /// Returns true if a filename inside `subagentsDirectory` is a metadata sidecar rather than a JSONL stream.
    func isSubagentMetadataFile(_ fileName: String) -> Bool

    /// Parses a sidecar metadata file (e.g. Claude's `agent-<id>.meta.json`).
    func parseSubagentMetadataFile(at path: String, subagentID: String) -> [LogStreamEvent]
}

/// Registry mapping `AgentKind` to its pluggable `AgentLogAdapter`.
public enum AgentLogAdapterRegistry {
    public static func adapter(for agentKind: AgentKind) -> (any AgentLogAdapter)? {
        switch agentKind {
        case .claude: ClaudeLogAdapter()
        case .agy: AgyLogAdapter()
        case .codex: CodexLogAdapter()
        case .pi: PiLogAdapter()
        case .shell: nil
        }
    }

    public static func discoverLatestTranscript(
        agentKind: AgentKind,
        context: TranscriptDiscoveryContext
    ) -> URL? {
        adapter(for: agentKind)?.discoverLatestTranscript(context: context)
    }

    public static func discoverLatestTranscript(
        agentKind: AgentKind,
        workingDirectory: String,
        claudeConfigDir: String? = nil,
        codexHomeDir: String? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        excludedTranscriptPaths: Set<String> = [],
        minimumModificationDate: Date? = nil
    ) -> URL? {
        discoverLatestTranscript(
            agentKind: agentKind,
            context: TranscriptDiscoveryContext(
                workingDirectory: workingDirectory,
                claudeConfigDir: claudeConfigDir,
                codexHomeDir: codexHomeDir,
                homeDirectory: homeDirectory,
                excludedTranscriptPaths: excludedTranscriptPaths,
                minimumModificationDate: minimumModificationDate
            )
        )
    }
}

// MARK: - Shared JSON & Text Parsing Helpers

public enum AdapterJSON {
    public static func parseObject(_ line: String) -> [String: Any]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{",
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return obj
    }

    public static func string(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns the first non-empty string value found across `keys` in `dict`.
    public static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = string(dict[key]) {
                return value
            }
        }
        return nil
    }

    /// Returns the first non-empty unquoted string value found across `keys` in `dict`.
    public static func firstUnquotedString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = unquoteJSONString(dict[key]) {
                return value
            }
        }
        return nil
    }

    /// Parses a JSON boolean strictly (`CFBooleanGetTypeID()` check prevents coercing numbers like `42` into `true`).
    public static func bool(_ raw: Any?) -> Bool? {
        if let num = raw as? NSNumber {
            guard CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
            return num.boolValue
        }
        if let b = raw as? Bool { return b }
        if let str = raw as? String {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    /// Parses a JSON integer while rejecting `CFBoolean` values.
    public static func int(_ raw: Any?) -> Int? {
        if let num = raw as? NSNumber {
            guard CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
            return num.intValue
        }
        if let str = unquoteJSONString(raw) {
            return Int(str)
        }
        return nil
    }

    /// Unwraps values that may be stored either as raw strings (`"Explore"`) or
    /// JSON-encoded string literals (`"\"Explore\""` as seen in Agy compact transcripts).
    public static func unquoteJSONString(_ raw: Any?) -> String? {
        guard var str = string(raw) else { return nil }
        if str.count >= 2, str.first == "\"", str.last == "\"",
           let data = str.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String
        {
            str = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return str.isEmpty ? nil : str
    }

    /// Decodes a JSON object or array stored inside a string value (e.g. Codex `function_call.arguments`).
    public static func parseEmbeddedJSON(_ raw: Any?) -> Any? {
        if raw is [String: Any] || raw is [Any] {
            return raw
        }
        guard let str = string(raw), let data = str.data(using: .utf8) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    public static func compactSummary(_ raw: String?, maxLength: Int = 96) -> String? {
        guard let raw else { return nil }
        let firstLine = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        guard !firstLine.isEmpty else { return nil }
        let collapsed = StringSanitizers.collapseWhitespace(firstLine, maxLength: maxLength)
        return collapsed.isEmpty ? nil : collapsed
    }

    public static func parseTimestamp(_ raw: Any?) -> Date? {
        DateParsing.parseTimestamp(raw)
    }

    public static func extractXMLTag(_ tag: String, from text: String) -> String? {
        StringSanitizers.extractXMLTag(tag, from: text)
    }

    public static func normalizePath(_ path: String) -> String {
        PathUtils.normalize(path)
    }

    public static func canonicalPath(_ path: String) -> String {
        PathUtils.canonicalPath(path)
    }
}

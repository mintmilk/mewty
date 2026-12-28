import Foundation

/// Normalized incremental subagent update emitted by any `AgentLogAdapter`.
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
        self.timestamp = timestamp
    }
}

/// Agent-agnostic incremental stream event produced from a single JSONL line or metadata file.
public enum LogStreamEvent: Equatable, Sendable {
    case sessionStatus(AgentStatus)
    case subagentUpsert(SubagentUpdate)
    case subagentMarkAllFinished(Date)
}

/// Lightweight per-session parser scratchpad passed `inout` across incremental JSONL lines
/// so adapters can correlate tool calls (`tool_use` / `invoke_subagent`) with later responses.
public struct AdapterParseState: Sendable {
    public struct TrackedCall: Sendable {
        public var id: String
        public var name: String?
        public var task: String?
        public var agentID: String?
        public var isAsync: Bool

        public init(
            id: String,
            name: String? = nil,
            task: String? = nil,
            agentID: String? = nil,
            isAsync: Bool = false
        ) {
            self.id = id
            self.name = name
            self.task = task
            self.agentID = agentID
            self.isAsync = isAsync
        }
    }

    public struct PendingInvocation: Sendable {
        public let tempID: String
        public let role: String?
        public let typeName: String?
        public let task: String?

        public init(tempID: String, role: String?, typeName: String?, task: String?) {
            self.tempID = tempID
            self.role = role
            self.typeName = typeName
            self.task = task
        }
    }

    public var mainTranscriptPath: String
    public var trackedCalls: [String: TrackedCall] = [:]
    public var pendingInvocations: [PendingInvocation] = []
    public var knownSubagentIDs: Set<String> = []
    public var sequence: Int = 0

    public init(mainTranscriptPath: String = "") {
        self.mainTranscriptPath = mainTranscriptPath
    }

    public mutating func nextSequenceID(prefix: String) -> String {
        sequence += 1
        return "\(prefix)-\(sequence)"
    }
}

/// Pluggable JSONL log adapter protocol for Coding Agents (`claude`, `agy`, `codex`, `pi`).
public protocol AgentLogAdapter: Sendable {
    var agentKind: AgentKind { get }

    /// Parses one complete JSONL line from the main agent session transcript.
    func parseMainTranscriptLine(_ line: String, state: inout AdapterParseState) -> [LogStreamEvent]

    /// Parses one complete JSONL line from a child subagent transcript file.
    func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent]

    /// Optional sidecar metadata file parser (e.g. Claude's `agent-<id>.meta.json`).
    func parseSubagentMetadataFile(at path: String, subagentID: String) -> [LogStreamEvent]

    /// Optional directory where child subagent transcripts appear (watched via kqueue).
    func subagentsDirectory(forMainTranscriptPath mainPath: String) -> String?

    /// Returns true if a filename inside `subagentsDirectory` is relevant to this adapter.
    func isRelevantSubagentFile(_ fileName: String) -> Bool

    /// Extracts canonical subagent ID from a filename inside `subagentsDirectory`.
    func subagentID(forSubagentFileName fileName: String) -> String?

    /// Returns true if a filename inside `subagentsDirectory` is a metadata sidecar rather than a JSONL stream.
    func isSubagentMetadataFile(_ fileName: String) -> Bool

    /// Best-effort 1-shot transcript discovery for an active tab when Hooks did not provide `transcript_path`.
    func discoverLatestTranscript(
        workingDirectory: String,
        claudeConfigDir: String?,
        codexHomeDir: String?,
        homeDirectory: URL
    ) -> URL?
}

public extension AgentLogAdapter {
    func parseSubagentMetadataFile(at _: String, subagentID _: String) -> [LogStreamEvent] { [] }
    func subagentsDirectory(forMainTranscriptPath _: String) -> String? { nil }
    func isRelevantSubagentFile(_: String) -> Bool { false }
    func subagentID(forSubagentFileName _: String) -> String? { nil }
    func isSubagentMetadataFile(_: String) -> Bool { false }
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
        workingDirectory: String,
        claudeConfigDir: String? = nil,
        codexHomeDir: String? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        adapter(for: agentKind)?.discoverLatestTranscript(
            workingDirectory: workingDirectory,
            claudeConfigDir: claudeConfigDir,
            codexHomeDir: codexHomeDir,
            homeDirectory: homeDirectory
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

    public static func bool(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let num = raw as? NSNumber { return num.boolValue }
        if let str = raw as? String {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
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
        let collapsed = firstLine.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    public static func parseTimestamp(_ raw: Any?) -> Date? {
        if let str = raw as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: str) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: str)
        }
        if let ms = raw as? Int64, ms > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: Double(ms) / 1000.0)
        }
        if let num = raw as? Double, num > 1_000_000_000 {
            return num > 1_000_000_000_000
                ? Date(timeIntervalSince1970: num / 1000.0)
                : Date(timeIntervalSince1970: num)
        }
        return nil
    }

    public static func extractXMLTag(_ tag: String, from text: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let start = text.range(of: open),
              let end = text.range(of: close, range: start.upperBound ..< text.endIndex)
        else {
            return nil
        }
        let value = text[start.upperBound ..< end.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    public static func normalizePath(_ path: String) -> String {
        var cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned
    }
}

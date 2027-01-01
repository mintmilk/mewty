import Foundation

/// Normalized incremental subagent update emitted by any `AgentLogAdapter` / `AgentSessionParser`.
public struct SubagentUpdate: Equatable, Sendable {
    public let id: String
    public let aliasIDs: [String]
    public let name: String?
    public let task: String?
    public let activity: String?
    /// `nil` when the record only carries details and leaves the state as it was.
    public let change: SubagentChange?
    public var transcriptPath: String?
    public let timestamp: Date

    public init(
        id: String,
        aliasIDs: [String] = [],
        name: String? = nil,
        task: String? = nil,
        activity: String? = nil,
        change: SubagentChange? = nil,
        transcriptPath: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.aliasIDs = aliasIDs
        self.name = name
        self.task = task
        self.activity = activity
        self.change = change
        self.transcriptPath = transcriptPath
        self.timestamp = timestamp
    }

    public static func started(
        id: String,
        aliasIDs: [String] = [],
        name: String? = nil,
        task: String? = nil,
        activity: String? = nil,
        transcriptPath: String? = nil,
        timestamp: Date = Date()
    ) -> SubagentUpdate {
        SubagentUpdate(
            id: id,
            aliasIDs: aliasIDs,
            name: name,
            task: task,
            activity: activity,
            change: .started,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        )
    }

    public static func activity(
        id: String,
        aliasIDs: [String] = [],
        name: String? = nil,
        task: String? = nil,
        activity: String? = nil,
        transcriptPath: String? = nil,
        timestamp: Date = Date()
    ) -> SubagentUpdate {
        SubagentUpdate(
            id: id,
            aliasIDs: aliasIDs,
            name: name,
            task: task,
            activity: activity,
            change: .progressed,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        )
    }

    public static func waitingInput(
        id: String,
        aliasIDs: [String] = [],
        name: String? = nil,
        task: String? = nil,
        activity: String? = "Waiting for input",
        transcriptPath: String? = nil,
        timestamp: Date = Date()
    ) -> SubagentUpdate {
        SubagentUpdate(
            id: id,
            aliasIDs: aliasIDs,
            name: name,
            task: task,
            activity: activity,
            change: .waitingInput,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        )
    }

    public static func finished(
        id: String,
        aliasIDs: [String] = [],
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
            name: name,
            task: task,
            activity: activity,
            change: .finished(isError: isError),
            transcriptPath: transcriptPath,
            timestamp: timestamp
        )
    }
}

/// Normalized incremental update for an agent's background command / scheduled task
/// (e.g. Agy `run_command` running asynchronously or `schedule` timers).
public struct BackgroundTaskUpdate: Equatable, Sendable {
    public let id: String
    public let summary: String?
    public let isFinished: Bool
    public let timestamp: Date

    public init(
        id: String,
        summary: String? = nil,
        isFinished: Bool,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.summary = summary
        self.isFinished = isFinished
        self.timestamp = timestamp
    }

    public static func started(
        id: String,
        summary: String? = nil,
        timestamp: Date = Date()
    ) -> BackgroundTaskUpdate {
        BackgroundTaskUpdate(id: id, summary: summary, isFinished: false, timestamp: timestamp)
    }

    public static func finished(
        id: String,
        timestamp: Date = Date()
    ) -> BackgroundTaskUpdate {
        BackgroundTaskUpdate(id: id, summary: nil, isFinished: true, timestamp: timestamp)
    }
}

/// Sidecar title lookup distinguishing provisional fallback previews (e.g. Agy `preview`)
/// from final summarized/explicit session titles so monitors keep watching for upgrades.
public struct SessionTitleLookup: Equatable, Sendable {
    public let title: String
    public let isProvisional: Bool

    public init(title: String, isProvisional: Bool = false) {
        self.title = title
        self.isProvisional = isProvisional
    }
}

/// Whether a record was already there when following began or was written since.
public enum LogEventOrigin: Equatable, Sendable {
    case liveLog
    case initialReplay
}

/// Agent-agnostic incremental stream event produced from a single JSONL line or metadata file.
public enum LogStreamEvent: Equatable, Sendable {
    case sessionStatus(AgentStatus)
    case sessionTurnCancelled
    /// A request failed. The agent may retry it, which its log does not say.
    case sessionRequestFailed
    /// The turn ended because a request failed, and the agent does not try again by itself.
    case sessionStoppedOnError
    case sessionTitle(String)
    case subagentUpsert(SubagentUpdate)
    case subagentMarkAllFinished(Date)
    case backgroundTaskUpsert(BackgroundTaskUpdate)
    /// Reconciles the full set of currently running background tasks (e.g. `manage_task(list)` or
    /// server restart). An empty array marks all previously tracked background tasks finished.
    case backgroundTaskSyncActive([BackgroundTaskUpdate], Date)
    case userPrompt(PromptHistoryEntry)
}

/// Shared parameter bundle passed to `AgentLogAdapter.discoverLatestTranscript(context:)`.
public struct TranscriptDiscoveryContext: Equatable, Sendable {
    public var workingDirectory: String
    public var sessionID: String?
    public var sessionPath: String?
    /// `true` when `sessionID` is a confirmed exact identifier (never guess another log if missing
    /// or occupied); `false` when `sessionID` is absent or only a fuzzy search hint.
    public var isExactSessionID: Bool
    /// Where the agent keeps its files, as `AgentDescriptor` locates it.
    public var agentDirectory: URL
    public var agentPID: pid_t?
    /// Canonical transcript paths currently occupied by other open tabs or other running agent
    /// processes — discovery must never attach these, even for exact IDs.
    public var occupiedTranscriptPaths: Set<String>
    /// Canonical transcript paths this tab previously left — forbidden for heuristic directory+time
    /// guessing, but recoverable when explicitly targeted by an exact ID or authoritative record.
    public var retiredTranscriptPaths: Set<String>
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
        sessionPath: String? = nil,
        isExactSessionID: Bool? = nil,
        agentDirectory: URL,
        agentPID: pid_t? = nil,
        occupiedTranscriptPaths: Set<String> = [],
        retiredTranscriptPaths: Set<String> = [],
        minimumModificationDate: Date? = nil,
        minimumCreationDate: Date? = nil,
        isResuming: Bool = false
    ) {
        self.workingDirectory = workingDirectory
        self.sessionID = sessionID
        self.sessionPath = sessionPath
        self.isExactSessionID = isExactSessionID ?? (sessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        self.agentDirectory = agentDirectory
        self.agentPID = agentPID
        self.occupiedTranscriptPaths = occupiedTranscriptPaths
        self.retiredTranscriptPaths = retiredTranscriptPaths
        self.minimumModificationDate = minimumModificationDate
        self.minimumCreationDate = minimumCreationDate
        self.isResuming = isResuming
    }
}

/// What an agent process itself authoritatively reports about its current conversation.
public enum CurrentTranscript: Equatable, Sendable {
    /// No authoritative process evidence is available; fall back to discovery.
    case unknown
    /// Authoritative evidence confirms the process is on `sessionID`, whose transcript file has not
    /// been written to disk yet. Distinct from `.unknown` so switching A -> B clears A immediately
    /// and retains B's identity while waiting for B's file.
    case notWrittenYet(sessionID: String)
    /// Authoritative evidence confirms the process is on `sessionID` at `path`.
    case at(path: String, sessionID: String)

    public var sessionID: String? {
        switch self {
        case .unknown: nil
        case let .notWrittenYet(sessionID), let .at(_, sessionID): sessionID
        }
    }
}

/// Stateful per-session parser owning private correlation state for one main session transcript.
/// Instances are confined to the caller's serial parsing queue (e.g. `AgentLogFollower`'s `ioQueue`).
public protocol AgentSessionParser: AnyObject, Sendable {
    var agentKind: AgentKind { get }
    var mainTranscriptPath: String { get }

    /// Parses one complete JSONL line from the main agent session transcript in a single pass.
    func parseMainTranscriptLine(_ line: String) -> [LogStreamEvent]
}

/// Pluggable JSONL log adapter protocol for Coding Agents (`claude`, `agy`, `pi`).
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

    /// Creates a stateful per-file line parser for one child subagent transcript stream.
    /// Adapters whose subagents can launch background tasks or timers override this so state is
    /// preserved across lines; others inherit the default stateless wrapper.
    func makeSubagentLineParser(
        subagentID: String,
        transcriptPath: String
    ) -> @Sendable (String) -> [LogStreamEvent]

    /// The transcript that the process `context.agentPID` is on, if the agent records that. This holds
    /// also after the user has moved it to another session.
    func currentTranscript(context: TranscriptDiscoveryContext) -> CurrentTranscript

    /// Best-effort 1-shot transcript discovery for an active tab, going by directory and time.
    func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL?

    /// The session a main transcript belongs to, going by where it is.
    func sessionID(forMainTranscriptPath mainPath: String) -> String?

    /// Optional out-of-band session title lookup for agents that persist conversation/thread titles
    /// in a sidecar database or index (e.g. Agy `conversation_summaries.db`)
    /// rather than emitting OSC 0/2 window titles. Always invoked off-MainActor.
    func readSessionTitle(forMainTranscriptPath mainPath: String) -> String?

    /// Structured sidecar title lookup distinguishing provisional previews from final titles.
    func readSessionTitleLookup(forMainTranscriptPath mainPath: String) -> SessionTitleLookup?

    /// Batched sidecar title lookup so multiple tabs backed by a shared title database (e.g. Agy
    /// `conversation_summaries.db`) resolve in a single read-only query.
    func readSessionTitleLookups(forMainTranscriptPaths mainPaths: [String]) -> [String: SessionTitleLookup]

    /// Optional file paths watched via `kqueue` for live out-of-band title updates.
    func sessionTitleWatchPaths(forMainTranscriptPath mainPath: String) -> [String]
}

public extension AgentLogAdapter {
    func makeSubagentLineParser(
        subagentID: String,
        transcriptPath: String
    ) -> @Sendable (String) -> [LogStreamEvent] {
        { line in
            parseSubagentTranscriptLine(line, subagentID: subagentID, transcriptPath: transcriptPath)
        }
    }

    func currentTranscript(context _: TranscriptDiscoveryContext) -> CurrentTranscript {
        .unknown
    }

    func sessionID(forMainTranscriptPath mainPath: String) -> String? {
        let name = URL(fileURLWithPath: mainPath).deletingPathExtension().lastPathComponent
        return name.isEmpty ? nil : name
    }

    func readSessionTitle(forMainTranscriptPath _: String) -> String? {
        nil
    }

    func readSessionTitleLookup(forMainTranscriptPath mainPath: String) -> SessionTitleLookup? {
        guard let title = readSessionTitle(forMainTranscriptPath: mainPath) else { return nil }
        return SessionTitleLookup(title: title, isProvisional: false)
    }

    func readSessionTitleLookups(forMainTranscriptPaths mainPaths: [String]) -> [String: SessionTitleLookup] {
        var result: [String: SessionTitleLookup] = [:]
        result.reserveCapacity(mainPaths.count)
        for path in mainPaths {
            if let lookup = readSessionTitleLookup(forMainTranscriptPath: path) {
                result[path] = lookup
            }
        }
        return result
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
        case .pi: PiLogAdapter()
        case .shell: nil
        }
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

    /// Reads a filesystem path from JSON without trimming legal leading or trailing spaces.
    public static func pathString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        return str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : str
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

    /// Decodes a JSON object or array stored inside a string value (e.g. tool call arguments).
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
}

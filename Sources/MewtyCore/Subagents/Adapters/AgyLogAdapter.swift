import Darwin
import Foundation
import SQLite3

/// Log adapter for Antigravity (`agy`) transcripts:
/// `~/.gemini/antigravity-cli/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`
///
/// Tracks:
/// - `PLANNER_RESPONSE.tool_calls`: `invoke_subagent`, `swarm` (`add`/`kill` with shard group
///   tracking), `send_message`, `manage_subagents` (`kill`/`kill_all`), `ask_question`.
/// - Alternate `parts[].functionCall` `invoke_subagent` calls.
/// - `GENERIC` tool outputs: all `"Created the following subagent: { ... }"` occurrences parsed
///   with a string-aware balanced-delimiter JSON scanner and `"active subagent(s): [...]"`.
/// - Incoming subagent `[Message] ... sender=<conversationId>` updates.
/// - Child subagent `transcript.jsonl` incremental tool calls (`ask_question` -> `.waitingInput`).
public struct AgyLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .agy

    /// What the process with this ID has open, and what others that run the same program do.
    typealias OpenPaths = @Sendable (pid_t) -> (own: [String], others: [String])

    private let openPaths: OpenPaths

    public init() {
        self.init { pid in
            (
                ProcessInspector.openPaths(pid: pid),
                ProcessInspector.otherInstances(of: pid).flatMap(ProcessInspector.openPaths)
            )
        }
    }

    init(openPaths: @escaping OpenPaths) {
        self.openPaths = openPaths
    }

    public func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser {
        AgySessionParser(mainTranscriptPath: mainTranscriptPath)
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        guard let obj = AdapterJSON.parseObject(line) else { return [] }
        let timestamp = AdapterJSON.parseTimestamp(obj["created_at"] ?? obj["timestamp"]) ?? Date()

        // Every run opens with a message to the subagent, also one that resumes it.
        if Self.opensTurn(obj) {
            return [.subagentUpsert(.started(
                id: subagentID,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        }

        guard AdapterJSON.string(obj["type"]) == "PLANNER_RESPONSE" else { return [] }
        let parsed = Self.inspectPlannerResponse(obj)

        if parsed.toolCalls.isEmpty {
            if parsed.status == "DONE" {
                return [.subagentUpsert(.finished(
                    id: subagentID,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }
            return []
        }

        if parsed.asksUser {
            return [.subagentUpsert(.waitingInput(
                id: subagentID,
                activity: "Waiting for input",
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        }
        return [.subagentUpsert(.activity(
            id: subagentID,
            activity: parsed.latestToolName,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        ))]
    }

    public func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL? {
        let agyHome = context.agentDirectory
        let brainDir = agyHome.appendingPathComponent("brain", isDirectory: true)

        var excludedCanonical = Set(
            context.excludedTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty }
        )

        // Tier 0: Exact conversation ID match (from CLI `-r <id>` / `--conversation <id>`).
        if let explicitID = Self.validatedConversationID(context.sessionID) {
            let direct = Self.transcriptURL(forConversationID: explicitID, agyHome: agyHome)
            let canonicalDirect = PathUtils.canonicalPath(direct.path)
            if FileManager.default.fileExists(atPath: direct.path),
               !excludedCanonical.contains(canonicalDirect)
            {
                return direct
            }
        }

        // Tier 1: The conversation the process has open. Everything below goes by directory and time,
        // which does not tell apart several that were started in one directory.
        if let agentPID = context.agentPID {
            let open = openPaths(agentPID)
            let ownTranscripts = Self.transcripts(ofConversationsIn: open.own, brainDir: brainDir)
                .filter { !excludedCanonical.contains($0.path) && Self.isMainTranscript($0) }
            if let latest = ownTranscripts.max(by: { Self.modificationDate($0) < Self.modificationDate($1) }) {
                return latest
            }
            excludedCanonical.formUnion(
                Self.transcripts(ofConversationsIn: open.others, brainDir: brainDir).map(\.path)
            )
        }

        let canonicalCwd = AdapterJSON.canonicalPath(context.workingDirectory)
        let normalizedCwd = AdapterJSON.normalizePath(context.workingDirectory)
        let candidateCWDs = (canonicalCwd.isEmpty || canonicalCwd == normalizedCwd)
            ? [normalizedCwd]
            : [canonicalCwd, normalizedCwd]
        let candidateCWDSet = Set(candidateCWDs.filter { !$0.isEmpty })

        let ignoreMaxAge = context.isResuming || (context.sessionID?.isEmpty == false)
        let defaultCutoff = ignoreMaxAge ? Date.distantPast : Date().addingTimeInterval(-60 * 60 * 24 * 3)
        let effectiveCutoff: Date
        if let minModDate = context.minimumModificationDate {
            effectiveCutoff = max(defaultCutoff, minModDate)
        } else {
            effectiveCutoff = defaultCutoff
        }
        let minCreationDate = context.minimumCreationDate

        // Tier 2: Tail `~/.gemini/antigravity-cli/history.jsonl` (written immediately on every
        // submitted prompt with exact `workspace` + `conversationId`, even when the transcript
        // itself never mentions the workspace path in its text).
        if !candidateCWDSet.isEmpty,
           let fromHistory = Self.discoverFromHistoryJSONL(
               historyURL: agyHome.appendingPathComponent("history.jsonl"),
               agyHome: agyHome,
               candidateCWDSet: candidateCWDSet,
               effectiveCutoff: effectiveCutoff,
               minCreationDate: minCreationDate,
               excludedCanonical: excludedCanonical
           )
        {
            return fromHistory
        }

        // Tier 3: Read-only query against `~/.gemini/antigravity-cli/conversation_summaries.db`
        // (covers resumed or newly created conversations with authoritative `workspace_uris`
        // and top-level `parent_conversation_id` / `non_top_level` columns).
        if !candidateCWDSet.isEmpty,
           let fromSummaries = Self.discoverFromConversationSummariesDB(
               dbURL: agyHome.appendingPathComponent("conversation_summaries.db"),
               agyHome: agyHome,
               candidateCWDSet: candidateCWDSet,
               effectiveCutoff: effectiveCutoff,
               minCreationDate: minCreationDate,
               excludedCanonical: excludedCanonical
           )
        {
            return fromSummaries
        }

        // Tier 4: Fallback scan of recent `brain/<id>/.system_generated/logs/transcript.jsonl`
        // files checking for workspace path mentions in the transcript prefix.
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: brainDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates: [(url: URL, date: Date)] = entries.compactMap { dirURL in
            let transcript = dirURL.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let modified = Self.eligibleTranscriptModificationDate(
                at: transcript,
                effectiveCutoff: effectiveCutoff,
                minCreationDate: minCreationDate,
                excludedCanonical: excludedCanonical
            ) else { return nil }
            return (transcript, modified)
        }
        .sorted { $0.date > $1.date }

        for candidate in candidates.prefix(20) {
            if Self.isEligibleMainTranscript(candidate.url, workingDirectories: candidateCWDs) {
                return candidate.url
            }
        }
        return nil
    }

    /// - Parameter openPaths: As the kernel gives them, without symbolic links.
    private static func transcripts(ofConversationsIn openPaths: [String], brainDir: URL) -> Set<URL> {
        let brain = PathUtils.canonicalPath(brainDir.path) + "/"
        let conversationIDs = Set(openPaths.compactMap { path in
            path.hasPrefix(brain) ? path.dropFirst(brain.count).split(separator: "/").first : nil
        })
        return Set(conversationIDs.map {
            URL(fileURLWithPath: "\(brain)\($0)/.system_generated/logs/transcript.jsonl")
        })
    }

    private static func isMainTranscript(_ url: URL) -> Bool {
        guard let firstLine = POSIXFileReader.readFirstLine(atPath: url.path, maxBytes: 64 * 1024) else {
            return false
        }
        return !isLikelySubagentTranscript(prefixText: String(decoding: firstLine, as: UTF8.self))
    }

    private static func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// The conversation is a directory: `<agyHome>/brain/<conversationID>/.system_generated/logs/transcript.jsonl`.
    public func sessionID(forMainTranscriptPath mainPath: String) -> String? {
        let components = URL(fileURLWithPath: mainPath).pathComponents
        guard let brain = components.lastIndex(of: "brain"), brain + 1 < components.count,
              !components[brain + 1].isEmpty
        else { return nil }
        return components[brain + 1]
    }

    // MARK: - User Prompts

    private static let recordTypesWithoutPrompt: Set<String> = [
        "PLANNER_RESPONSE",
        "GENERIC",
        "SYSTEM_MESSAGE",
        "TOOL_RESPONSE",
    ]

    static func prompt(in record: [String: Any]) -> PromptHistoryEntry? {
        let type = record["type"] as? String
        if let type, recordTypesWithoutPrompt.contains(type) { return nil }

        let message = record["message"] as? [String: Any]
        let role = record["role"] as? String ?? message?["role"] as? String
        guard type == "USER_INPUT" || role?.lowercased() == "user",
              let content = PromptRecord.text(in: record["content"] ?? message?["content"] ?? record["text"])?
              .trimmingCharacters(in: .whitespacesAndNewlines),
              // A system message may quote a request.
              !content.hasPrefix("<SYSTEM_MESSAGE>")
        else { return nil }

        let request = StringSanitizers.extractXMLTag("USER_REQUEST", from: content)
        if request == nil,
           content.contains("<SYSTEM_MESSAGE>")
           || content.hasPrefix("[Message]")
           || content.hasPrefix("Created the following subagent:")
        {
            return nil
        }
        return PromptRecord.entry(
            .agy,
            text: request ?? content,
            ids: [record["id"], record["uuid"]],
            timestamp: AdapterJSON.parseTimestamp(record["created_at"] ?? record["timestamp"])
        )
    }

    // MARK: - Finding Files

    /// Validates a conversation ID against path traversal before constructing a `brain/<cid>` URL.
    fileprivate static func validatedConversationID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..")
        else { return nil }
        return trimmed
    }

    private static func transcriptURL(forConversationID conversationID: String, agyHome: URL) -> URL {
        agyHome
            .appendingPathComponent("brain", isDirectory: true)
            .appendingPathComponent(conversationID, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
    }

    /// Extracts `<agyHome>` and `<conversationID>` from
    /// `<agyHome>/brain/<conversationID>/.system_generated/logs/transcript.jsonl`.
    public static func conversationContext(
        fromMainTranscriptPath mainPath: String
    ) -> (agyHome: URL, conversationID: String)? {
        guard !mainPath.isEmpty,
              let brainRange = mainPath.range(of: "/brain/", options: .backwards)
        else { return nil }
        let agyHomePath = String(mainPath[..<brainRange.lowerBound])
        guard !agyHomePath.isEmpty else { return nil }
        let afterBrain = mainPath[brainRange.upperBound...]
        let rawCID = String(afterBrain.prefix { $0 != "/" })
        guard let cid = validatedConversationID(rawCID) else { return nil }
        return (URL(fileURLWithPath: agyHomePath, isDirectory: true), cid)
    }

    /// Reads the live conversation title (falling back to `preview` while the summarizer has not
    /// written a title yet) from `<agyHome>/conversation_summaries.db` using a read-only primary-key lookup.
    public func readSessionTitle(forMainTranscriptPath mainPath: String) -> String? {
        readSessionTitleLookup(forMainTranscriptPath: mainPath)?.title
    }

    public func readSessionTitleLookup(forMainTranscriptPath mainPath: String) -> SessionTitleLookup? {
        guard let ctx = Self.conversationContext(fromMainTranscriptPath: mainPath) else {
            return nil
        }
        let dbPath = ctx.agyHome.appendingPathComponent("conversation_summaries.db").path
        let query = """
        SELECT title, preview
        FROM conversation_summaries
        WHERE conversation_id = ?
        LIMIT 1
        """
        return SQLiteReadOnly.withDatabase(atPath: dbPath) { db in
            SQLiteReadOnly.withStatement(db: db, sql: query) { stmt in
                guard SQLiteReadOnly.bindText(stmt, index: 1, value: ctx.conversationID),
                      sqlite3_step(stmt) == SQLITE_ROW
                else { return nil }

                if let rawTitle = SQLiteReadOnly.columnString(stmt, index: 0),
                   let cleaned = AdapterJSON.compactSummary(rawTitle, maxLength: 120)
                {
                    return SessionTitleLookup(title: cleaned, isProvisional: false)
                }
                if let rawPreview = SQLiteReadOnly.columnString(stmt, index: 1),
                   let cleaned = AdapterJSON.compactSummary(rawPreview, maxLength: 120)
                {
                    return SessionTitleLookup(title: cleaned, isProvisional: true)
                }
                return nil
            }
        }
    }

    public func sessionTitleWatchPaths(forMainTranscriptPath mainPath: String) -> [String] {
        guard let ctx = Self.conversationContext(fromMainTranscriptPath: mainPath) else {
            return []
        }
        let dbPath = ctx.agyHome.appendingPathComponent("conversation_summaries.db").path
        return [dbPath, dbPath + "-wal"]
    }

    // MARK: - Authoritative Agy Discovery Helpers

    private static let historyTailReadBytes = 128 * 1024

    private static func discoverFromHistoryJSONL(
        historyURL: URL,
        agyHome: URL,
        candidateCWDSet: Set<String>,
        effectiveCutoff: Date,
        minCreationDate: Date?,
        excludedCanonical: Set<String>
    ) -> URL? {
        guard let tailText = readFileTailUTF8(at: historyURL, maxBytes: historyTailReadBytes),
              !tailText.isEmpty
        else { return nil }

        var checkedConversationIDs = Set<String>()
        for rawLine in tailText.split(whereSeparator: \.isNewline).reversed() {
            let line = String(rawLine)
            guard line.contains("conversationId"),
                  let obj = AdapterJSON.parseObject(line),
                  let cid = validatedConversationID(AdapterJSON.string(obj["conversationId"])),
                  let workspace = AdapterJSON.string(obj["workspace"])
            else { continue }

            // `history.jsonl` is chronologically ordered; once timestamps fall before our cutoff
            // (with a small 5s clock skew buffer) we can stop scanning older entries.
            if let entryDate = AdapterJSON.parseTimestamp(obj["timestamp"]),
               entryDate < effectiveCutoff.addingTimeInterval(-5.0)
            {
                break
            }

            guard matchesWorkspacePath(workspace, against: candidateCWDSet) else { continue }
            guard checkedConversationIDs.insert(cid).inserted else { continue }

            let transcriptURL = transcriptURL(forConversationID: cid, agyHome: agyHome)
            if isEligibleMainTranscriptMetadata(
                at: transcriptURL,
                effectiveCutoff: effectiveCutoff,
                minCreationDate: minCreationDate,
                excludedCanonical: excludedCanonical
            ) {
                return transcriptURL
            }
        }
        return nil
    }

    private static func discoverFromConversationSummariesDB(
        dbURL: URL,
        agyHome: URL,
        candidateCWDSet: Set<String>,
        effectiveCutoff: Date,
        minCreationDate: Date?,
        excludedCanonical: Set<String>
    ) -> URL? {
        let query = """
        SELECT conversation_id, workspace_uris
        FROM conversation_summaries
        WHERE COALESCE(parent_conversation_id, '') = ''
          AND COALESCE(non_top_level, 0) = 0
        ORDER BY last_modified_time DESC
        LIMIT 40
        """
        return SQLiteReadOnly.withDatabase(atPath: dbURL.path) { db in
            SQLiteReadOnly.withStatement(db: db, sql: query) { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let rawCID = SQLiteReadOnly.columnString(stmt, index: 0),
                          let cid = validatedConversationID(rawCID),
                          let urisRaw = SQLiteReadOnly.columnString(stmt, index: 1),
                          workspaceURIsMatch(urisRaw, against: candidateCWDSet)
                    else { continue }

                    let transcriptURL = transcriptURL(forConversationID: cid, agyHome: agyHome)
                    // Tier 2 already filters top-level main conversations via SQLite schema
                    // (`parent_conversation_id = '' AND non_top_level = 0`), so verify file
                    // eligibility directly without fragile transcript text heuristics.
                    if eligibleTranscriptModificationDate(
                        at: transcriptURL,
                        effectiveCutoff: effectiveCutoff,
                        minCreationDate: minCreationDate,
                        excludedCanonical: excludedCanonical
                    ) != nil {
                        return transcriptURL
                    }
                }
                return nil
            }
        }
    }

    private static func eligibleTranscriptModificationDate(
        at url: URL,
        effectiveCutoff: Date,
        minCreationDate: Date?,
        excludedCanonical: Set<String>
    ) -> Date? {
        if !excludedCanonical.isEmpty {
            let canonical = PathUtils.canonicalPath(url.path)
            if excludedCanonical.contains(canonical) {
                return nil
            }
        }
        guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]),
              vals.isRegularFile == true,
              let modified = vals.contentModificationDate,
              modified >= effectiveCutoff
        else { return nil }
        if let minCreationDate,
           let created = vals.creationDate,
           created < minCreationDate
        {
            return nil
        }
        return modified
    }

    private static func isEligibleMainTranscriptMetadata(
        at url: URL,
        effectiveCutoff: Date,
        minCreationDate: Date?,
        excludedCanonical: Set<String>
    ) -> Bool {
        guard eligibleTranscriptModificationDate(
            at: url,
            effectiveCutoff: effectiveCutoff,
            minCreationDate: minCreationDate,
            excludedCanonical: excludedCanonical
        ) != nil else {
            return false
        }
        return isMainTranscript(url)
    }

    private static func matchesWorkspacePath(_ rawWorkspace: String, against candidateCWDSet: Set<String>) -> Bool {
        let normalized = AdapterJSON.normalizePath(rawWorkspace)
        if !normalized.isEmpty, candidateCWDSet.contains(normalized) {
            return true
        }
        let canonical = AdapterJSON.canonicalPath(rawWorkspace)
        if !canonical.isEmpty, candidateCWDSet.contains(canonical) {
            return true
        }
        return false
    }

    private static func workspaceURIsMatch(_ rawJSON: String, against candidateCWDSet: Set<String>) -> Bool {
        guard let data = rawJSON.data(using: .utf8),
              let uris = try? JSONSerialization.jsonObject(with: data) as? [String]
        else { return false }

        for rawURI in uris {
            let path: String
            if rawURI.hasPrefix("file://"), let parsed = URL(string: rawURI) {
                path = parsed.path
            } else {
                path = rawURI
            }
            if matchesWorkspacePath(path, against: candidateCWDSet) {
                return true
            }
        }
        return false
    }

    private static func readFileTailUTF8(at url: URL, maxBytes: Int) -> String? {
        guard let slice = POSIXFileReader.readTail(
            atPath: url.path,
            maxBytes: maxBytes,
            dropLeadingPartialLine: true
        ), !slice.isEmpty else { return nil }
        return String(decoding: slice, as: UTF8.self)
    }

    // MARK: - Shared Internal Helpers

    fileprivate struct PlannerResponseSummary {
        let status: String?
        let toolCalls: [(name: String, args: [String: Any])]
        let asksUser: Bool
        let latestToolName: String?
    }

    /// Whether this is something the agent is about to answer: a request, or a message from another
    /// agent or a background task.
    fileprivate static func opensTurn(_ record: [String: Any]) -> Bool {
        switch record["type"] as? String {
        case "USER_INPUT":
            true
        case "SYSTEM_MESSAGE":
            (record["content"] as? String)?.contains("[Message]") == true
        default:
            false
        }
    }

    fileprivate static func inspectPlannerResponse(_ obj: [String: Any]) -> PlannerResponseSummary {
        let status = AdapterJSON.string(obj["status"])
        let rawCalls = obj["tool_calls"] as? [[String: Any]] ?? []
        var calls: [(name: String, args: [String: Any])] = []
        calls.reserveCapacity(rawCalls.count)
        var asksUser = false
        var latestToolName: String?

        for call in rawCalls {
            let name = AdapterJSON.string(call["name"]) ?? ""
            let args = call["args"] as? [String: Any] ?? [:]
            calls.append((name: name, args: args))
            if name == "ask_question" {
                asksUser = true
            } else if !name.isEmpty {
                latestToolName = name
            }
        }
        return PlannerResponseSummary(
            status: status,
            toolCalls: calls,
            asksUser: asksUser,
            latestToolName: latestToolName
        )
    }

    /// Reads up to 16KB with lossy UTF-8 decoding (safe across multi-byte boundaries), verifies
    /// the transcript belongs to a main session (NOT a child subagent conversation stored in the
    /// same `~/.gemini/antigravity-cli/brain/` folder), and checks for a path-boundary-aware
    /// workspace match so `/Users/dev/app` never matches `/Users/dev/app-v2`.
    fileprivate static func isEligibleMainTranscript(
        _ url: URL,
        workingDirectories: [String]
    ) -> Bool {
        guard let prefixData = POSIXFileReader.readPrefix(atPath: url.path, maxBytes: 16 * 1024),
              !prefixData.isEmpty
        else {
            return false
        }
        let prefixText = String(decoding: prefixData, as: UTF8.self)
        if isLikelySubagentTranscript(prefixText: prefixText) {
            return false
        }
        return workingDirectories.contains { cwd in
            !cwd.isEmpty && containsWorkspacePath(cwd, in: prefixText)
        }
    }

    private static func isLikelySubagentTranscript(prefixText: String) -> Bool {
        if prefixText.contains("<subagent_reminder>")
            || prefixText.contains("You are running as a subagent, invoked by a caller agent")
            || prefixText.contains("\"parentConversationId\"")
            || prefixText.contains("\"parent_conversation_id\"")
            || prefixText.contains("\"isSubagent\":true")
            || prefixText.contains("\"is_subagent\":true")
        {
            return true
        }

        // Subagent transcripts begin directly with a `SYSTEM_MESSAGE` / `[Message] ... sender=...`
        // envelope from the caller agent rather than an interactive user request.
        for line in prefixText.split(whereSeparator: \.isNewline).prefix(3) {
            guard let obj = AdapterJSON.parseObject(String(line)) else { continue }
            let type = AdapterJSON.string(obj["type"])
            if type == "SYSTEM_MESSAGE" {
                return true
            }
            if type == "USER_INPUT",
               let content = obj["content"] as? String,
               content.contains("[Message]"),
               content.contains("sender="),
               !content.contains("<USER_REQUEST>")
            {
                return true
            }
            // First valid structured entry checked; stop inspecting.
            break
        }
        return false
    }

    fileprivate static func containsWorkspacePath(_ workspacePath: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: workspacePath, range: searchStart ..< text.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                beforeOK = !isPathContinuationChar(prev) && prev != "/"
            }

            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                let next = text[range.upperBound]
                // Trailing `/` (file inside workspace) or delimiter is valid; `-v2` or `2` is not.
                afterOK = (next == "/") || !isPathContinuationChar(next)
            }

            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isPathContinuationChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == "."
    }
}

// MARK: - Stateful Per-Session Parser

private final class AgySessionParser: AgentSessionParser, @unchecked Sendable {
    private struct PendingInvocation {
        let tempID: String
        let role: String?
        let typeName: String?
        let task: String?
    }

    private static let waitingMessageCues: [String] = [
        "blocked",
        "need your input",
        "needs your input",
        "waiting for input",
        "clarification",
        "approval required",
        "permission required",
        "需要确认",
        "等待输入",
    ]

    private static let completionMessageCues: [String] = [
        "status=done",
        "status=completed",
        "status=finished",
        "status=failed",
        "status=error",
        "task complete",
        "all done",
        "completed",
        "finished",
        "已完成",
    ]

    private static let failureMessageCues: [String] = [
        "status=failed",
        "status=error",
        "fatal error",
        "aborted",
        "crashed",
    ]

    private static let explicitCompletionStatusCues: [String] = [
        "status=done",
        "status=completed",
        "status=finished",
        "status=failed",
        "status=error",
    ]

    private static let maxPendingInvocations = 64
    private static let maxKnownSubagentIDs = 512

    let agentKind: AgentKind = .agy
    let mainTranscriptPath: String

    private var pendingInvocations: [PendingInvocation] = []
    private var swarmGroups: [String: [String]] = [:]
    private var knownSubagentIDs: Set<String> = []
    private var sequence: Int = 0

    init(mainTranscriptPath: String) {
        self.mainTranscriptPath = mainTranscriptPath
    }

    func parseMainTranscriptLine(_ line: String, extractPrompts: Bool) -> [LogStreamEvent] {
        let mayContainSubagent = line.contains("PLANNER_RESPONSE")
            || line.contains("GENERIC")
            || line.contains("USER_INPUT")
            || line.contains("SYSTEM_MESSAGE")
            || line.contains("functionCall")
        let mayContainPrompt = extractPrompts
            && (line.contains("\"role\"") || line.contains("USER_INPUT") || line.contains("USER_REQUEST"))
        guard mayContainSubagent || mayContainPrompt else { return [] }

        guard let obj = AdapterJSON.parseObject(line) else { return [] }
        let timestamp = AdapterJSON.parseTimestamp(obj["created_at"] ?? obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        // Single-pass user prompt extraction on the already-parsed JSON dict.
        if extractPrompts,
           let prompt = AgyLogAdapter.prompt(in: obj)
        {
            events.append(.userPrompt(prompt))
        }

        if let type = AdapterJSON.string(obj["type"]) {
            switch type {
            case "PLANNER_RESPONSE":
                let parsed = AgyLogAdapter.inspectPlannerResponse(obj)
                if parsed.toolCalls.isEmpty {
                    if parsed.status == "DONE" {
                        events.append(.sessionStatus(.idle))
                    }
                } else {
                    for call in parsed.toolCalls {
                        switch call.name {
                        case "invoke_subagent":
                            events.append(recordInvokeSubagent(
                                explicitCallID: nil,
                                args: call.args,
                                timestamp: timestamp
                            ))

                        case "swarm":
                            events.append(contentsOf: parseSwarmToolCall(args: call.args, timestamp: timestamp))

                        case "send_message":
                            if let recipient = AdapterJSON.unquoteJSONString(call.args["Recipient"]),
                               !recipient.isEmpty
                            {
                                let msgPreview = AdapterJSON.compactSummary(
                                    AdapterJSON.unquoteJSONString(call.args["Message"]),
                                    maxLength: 60
                                )
                                knownSubagentIDs.insert(recipient)
                                events.append(.subagentUpsert(.activity(
                                    id: recipient,
                                    activity: msgPreview,
                                    transcriptPath: siblingTranscriptPath(forConversationID: recipient),
                                    timestamp: timestamp
                                )))
                            }

                        case "manage_subagents":
                            let action = AdapterJSON.unquoteJSONString(call.args["Action"])?.lowercased()
                            if action == "kill_all" {
                                swarmGroups.removeAll()
                                events.append(.subagentMarkAllFinished(timestamp))
                            } else if action == "kill" {
                                for cid in parseStringArrayArg(call.args["ConversationIds"]) {
                                    events.append(.subagentUpsert(.finished(id: cid, timestamp: timestamp)))
                                }
                            }

                        default:
                            break
                        }
                    }
                    events.append(.sessionStatus(parsed.asksUser ? .waitingInput : .running))
                }

            case "GENERIC", "USER_INPUT", "SYSTEM_MESSAGE":
                if let content = obj["content"] as? String {
                    events.append(contentsOf: parseGenericContent(content, timestamp: timestamp))
                }
                if AgyLogAdapter.opensTurn(obj) {
                    events.append(.sessionStatus(.running))
                }

            default:
                break
            }
        }

        // Also support alternate `parts[].functionCall` format, recording pending invocations cleanly.
        if let parts = obj["parts"] as? [[String: Any]] {
            for part in parts {
                if let fc = part["functionCall"] as? [String: Any],
                   AdapterJSON.string(fc["name"]) == "invoke_subagent"
                {
                    let args = fc["args"] as? [String: Any] ?? [:]
                    let explicitID = AdapterJSON.string(fc["id"])
                    events.append(recordInvokeSubagent(
                        explicitCallID: explicitID,
                        args: args,
                        timestamp: timestamp
                    ))
                }
            }
        }

        return events
    }

    // MARK: - Private Helpers

    private func nextSequenceID(prefix: String) -> String {
        sequence += 1
        return "\(prefix)-\(sequence)"
    }

    private func appendPendingInvocation(_ invocation: PendingInvocation) {
        if pendingInvocations.count >= Self.maxPendingInvocations {
            pendingInvocations.removeFirst(pendingInvocations.count - Self.maxPendingInvocations + 1)
        }
        pendingInvocations.append(invocation)
    }

    private func recordKnownSubagentID(_ id: String) {
        if knownSubagentIDs.count >= Self.maxKnownSubagentIDs && !knownSubagentIDs.contains(id) {
            knownSubagentIDs.removeAll(keepingCapacity: true)
        }
        knownSubagentIDs.insert(id)
    }

    private func recordInvokeSubagent(
        explicitCallID: String?,
        args: [String: Any],
        timestamp: Date
    ) -> LogStreamEvent {
        let role = AdapterJSON.unquoteJSONString(args["Role"])
        let typeName = AdapterJSON.unquoteJSONString(args["TypeName"])
        let prompt = AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(args["Prompt"]))
        let tempID = explicitCallID ?? nextSequenceID(prefix: "agy-sub")
        let displayName = role ?? typeName ?? "Subagent"

        appendPendingInvocation(
            PendingInvocation(
                tempID: tempID,
                role: role,
                typeName: typeName,
                task: prompt
            )
        )
        recordKnownSubagentID(tempID)

        return .subagentUpsert(.started(
            id: tempID,
            name: displayName,
            task: prompt,
            timestamp: timestamp
        ))
    }

    private func parseSwarmToolCall(args: [String: Any], timestamp: Date) -> [LogStreamEvent] {
        guard let action = AdapterJSON.unquoteJSONString(args["action"])?.lowercased(),
              let baseName = AdapterJSON.unquoteJSONString(args["name"])
        else { return [] }

        switch action {
        case "add":
            let brief = AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(args["brief"]))
            let tasks = parseStringArrayArg(args["tasks"])
            if !tasks.isEmpty {
                var spawnedIDs: [String] = []
                let updates: [LogStreamEvent] = tasks.enumerated().map { idx, slice in
                    let workerName = "\(baseName)-\(idx + 1)"
                    let resolvedTask = AdapterJSON.compactSummary(slice) ?? brief
                    spawnedIDs.append(workerName)
                    recordKnownSubagentID(workerName)
                    appendPendingInvocation(PendingInvocation(
                        tempID: workerName,
                        role: workerName,
                        typeName: "swarm",
                        task: resolvedTask
                    ))
                    return .subagentUpsert(.started(
                        id: workerName,
                        name: workerName,
                        task: resolvedTask,
                        timestamp: timestamp
                    ))
                }
                registerSwarmGroup(baseName: baseName, workerIDs: spawnedIDs)
                return updates
            }

            if let count = AdapterJSON.int(args["n"]), count > 1 {
                let capped = min(count, 64)
                var spawnedIDs: [String] = []
                let updates: [LogStreamEvent] = (1 ... capped).map { idx in
                    let workerName = "\(baseName)-\(idx)"
                    spawnedIDs.append(workerName)
                    recordKnownSubagentID(workerName)
                    appendPendingInvocation(PendingInvocation(
                        tempID: workerName,
                        role: workerName,
                        typeName: "swarm",
                        task: brief
                    ))
                    return .subagentUpsert(.started(
                        id: workerName,
                        name: workerName,
                        task: brief,
                        timestamp: timestamp
                    ))
                }
                registerSwarmGroup(baseName: baseName, workerIDs: spawnedIDs)
                return updates
            }

            recordKnownSubagentID(baseName)
            appendPendingInvocation(PendingInvocation(
                tempID: baseName,
                role: baseName,
                typeName: "swarm",
                task: brief
            ))
            registerSwarmGroup(baseName: baseName, workerIDs: [baseName])
            return [.subagentUpsert(.started(
                id: baseName,
                name: baseName,
                task: brief,
                timestamp: timestamp
            ))]

        case "kill":
            if baseName.lowercased() == "all" {
                swarmGroups.removeAll()
                return [.subagentMarkAllFinished(timestamp)]
            }
            if let shards = swarmGroups.removeValue(forKey: baseName), !shards.isEmpty {
                return shards.map { shardID in
                    .subagentUpsert(.finished(id: shardID, timestamp: timestamp))
                }
            }
            // Individual shard kill (e.g. `audit-1`): prune from any tracked group too.
            for (groupName, var members) in swarmGroups {
                if let idx = members.firstIndex(of: baseName) {
                    members.remove(at: idx)
                    if members.isEmpty {
                        swarmGroups.removeValue(forKey: groupName)
                    } else {
                        swarmGroups[groupName] = members
                    }
                }
            }
            return [.subagentUpsert(.finished(id: baseName, timestamp: timestamp))]

        default:
            return []
        }
    }

    private func registerSwarmGroup(baseName: String, workerIDs: [String]) {
        var existing = swarmGroups[baseName] ?? []
        for id in workerIDs where !existing.contains(id) {
            existing.append(id)
        }
        swarmGroups[baseName] = existing
    }

    private func parseGenericContent(_ content: String, timestamp: Date) -> [LogStreamEvent] {
        var events: [LogStreamEvent] = []

        // 1. Scan ALL `"Created the following subagent:"` occurrences using a string-aware
        //    balanced-delimiter JSON scanner.
        let createdMarker = "Created the following subagent:"
        var searchStart = content.startIndex
        while let markerRange = content.range(of: createdMarker, range: searchStart ..< content.endIndex) {
            let tail = content[markerRange.upperBound...]
            guard let extracted = Self.extractBalancedJSON(in: tail, open: "{", close: "}") else {
                searchStart = markerRange.upperBound
                continue
            }
            searchStart = extracted.endIndex

            guard let data = extracted.json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cid = AdapterJSON.string(dict["conversationId"])
            else {
                continue
            }

            let role = AdapterJSON.string(dict["role"])
            let typeName = AdapterJSON.string(dict["type"])
            let matchedPending = popMatchingPending(role: role, typeName: typeName)
            let aliases = matchedPending.map { [$0.tempID] } ?? []
            let childTranscript = siblingTranscriptPath(forConversationID: cid)
            recordKnownSubagentID(cid)
            events.append(.subagentUpsert(.started(
                id: cid,
                aliasIDs: aliases,
                name: role ?? matchedPending?.role ?? typeName ?? "Subagent",
                task: matchedPending?.task,
                transcriptPath: childTranscript,
                timestamp: timestamp
            )))
        }

        // 2. `You have N active subagent(s):\n[{"role":...,"type":...,"conversationId":...,"state":...}]`
        if let marker = content.range(of: "active subagent(s):") {
            let tail = content[marker.upperBound...]
            if let extracted = Self.extractBalancedJSON(in: tail, open: "[", close: "]"),
               let data = extracted.json.data(using: .utf8),
               let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            {
                for item in array {
                    guard let cid = AdapterJSON.string(item["conversationId"]) else { continue }
                    let role = AdapterJSON.firstString(in: item, keys: ["role", "type"])
                    let rawState = AdapterJSON.string(item["state"])?.lowercased()
                    let transcriptPath = siblingTranscriptPath(forConversationID: cid)
                    recordKnownSubagentID(cid)

                    switch rawState {
                    case "waiting", "blocked", "waiting_input", "needs_input":
                        events.append(.subagentUpsert(.waitingInput(
                            id: cid,
                            name: role,
                            activity: nil,
                            transcriptPath: transcriptPath,
                            timestamp: timestamp
                        )))
                    case "done", "completed", "finished", "stopped", "killed", "idle":
                        events.append(.subagentUpsert(.finished(
                            id: cid,
                            name: role,
                            isError: false,
                            transcriptPath: transcriptPath,
                            timestamp: timestamp
                        )))
                    case "error", "failed":
                        events.append(.subagentUpsert(.finished(
                            id: cid,
                            name: role,
                            isError: true,
                            transcriptPath: transcriptPath,
                            timestamp: timestamp
                        )))
                    default:
                        events.append(.subagentUpsert(.started(
                            id: cid,
                            name: role,
                            transcriptPath: transcriptPath,
                            timestamp: timestamp
                        )))
                    }
                }
            }
        }

        // 3. `Message sent to "<conversationId>".` starts another run if the last one was over.
        if let recipient = Self.value(after: "\nMessage sent to \"", upTo: { $0 == "\"" }, in: content),
           knownSubagentIDs.contains(recipient)
        {
            events.append(.subagentUpsert(.started(
                id: recipient,
                transcriptPath: siblingTranscriptPath(forConversationID: recipient),
                timestamp: timestamp
            )))
        }

        // 4. Incoming `[Message] timestamp=<date> sender=<conversationId> ... content=<text>` from a
        //    subagent. It is handed over when this agent has time for it, by which time the subagent
        //    may be doing something else, so what counts is when it was sent.
        if content.contains("[Message]"),
           let senderID = Self.value(after: "sender=", upTo: \.isWhitespace, in: content)
        {
            if !senderID.contains("/task-"), knownSubagentIDs.contains(senderID) {
                let sentAt = AdapterJSON.parseTimestamp(
                    Self.value(after: "[Message] timestamp=", upTo: \.isWhitespace, in: content)
                )
                let timestamp = sentAt.map { min($0, timestamp) } ?? timestamp
                let messageBody = Self.extractMessageContentBody(from: content)
                let bodySummary = AdapterJSON.compactSummary(messageBody, maxLength: 72)
                let lower = (messageBody ?? content).lowercased()

                // Check explicit machine-readable completion markers (`status=done`, `status=failed`)
                // before prose waiting cues so completion summaries mentioning "blocked" in prose
                // are not falsely flagged as waiting for input.
                if Self.explicitCompletionStatusCues.contains(where: {
                    StringSanitizers.containsPhrase($0, inLowercased: lower, rejectNegated: false)
                }) {
                    let isError = Self.failureMessageCues.contains(where: {
                        StringSanitizers.containsPhrase($0, inLowercased: lower, rejectNegated: true)
                    })
                    events.append(.subagentUpsert(.finished(
                        id: senderID,
                        activity: bodySummary,
                        isError: isError,
                        timestamp: timestamp
                    )))
                } else if Self.waitingMessageCues.contains(where: {
                    StringSanitizers.containsPhrase($0, inLowercased: lower, rejectNegated: true)
                }) {
                    events.append(.subagentUpsert(.waitingInput(
                        id: senderID,
                        activity: bodySummary ?? "Waiting for input",
                        timestamp: timestamp
                    )))
                } else if Self.completionMessageCues.contains(where: {
                    StringSanitizers.containsPhrase($0, inLowercased: lower, rejectNegated: true)
                }) {
                    let isError = Self.failureMessageCues.contains(where: {
                        StringSanitizers.containsPhrase($0, inLowercased: lower, rejectNegated: true)
                    })
                    events.append(.subagentUpsert(.finished(
                        id: senderID,
                        activity: bodySummary,
                        isError: isError,
                        timestamp: timestamp
                    )))
                } else {
                    // Intermediate progress update or non-English message: keep running and surface
                    // summary rather than prematurely marking the subagent finished.
                    events.append(.subagentUpsert(.activity(
                        id: senderID,
                        activity: bodySummary,
                        timestamp: timestamp
                    )))
                }
            }
        }

        return events
    }

    private func popMatchingPending(role: String?, typeName: String?) -> PendingInvocation? {
        guard !pendingInvocations.isEmpty else { return nil }

        // 1. Exact match on both role and typeName (when both provided).
        if let role, let typeName,
           let idx = pendingInvocations.firstIndex(where: {
               $0.role?.caseInsensitiveCompare(role) == .orderedSame
                   && $0.typeName?.caseInsensitiveCompare(typeName) == .orderedSame
           })
        {
            return pendingInvocations.remove(at: idx)
        }

        // 2. Match on role when provided.
        if let role,
           let idx = pendingInvocations.firstIndex(where: {
               $0.role?.caseInsensitiveCompare(role) == .orderedSame
           })
        {
            return pendingInvocations.remove(at: idx)
        }

        // 3. Match on typeName only if pending item has no conflicting role.
        if let typeName,
           let idx = pendingInvocations.firstIndex(where: { pending in
               guard pending.typeName?.caseInsensitiveCompare(typeName) == .orderedSame else {
                   return false
               }
               if let role, let pendingRole = pending.role {
                   return pendingRole.caseInsensitiveCompare(role) == .orderedSame
               }
               return true
           })
        {
            return pendingInvocations.remove(at: idx)
        }

        // 4. Only match an untyped/unnamed pending invocation (never blindly steal a mismatched entry).
        if let idx = pendingInvocations.firstIndex(where: { $0.role == nil && $0.typeName == nil }) {
            return pendingInvocations.remove(at: idx)
        }
        if role == nil && typeName == nil && pendingInvocations.count == 1 {
            return pendingInvocations.removeFirst()
        }
        return nil
    }

    private func siblingTranscriptPath(forConversationID conversationID: String) -> String? {
        guard let validID = AgyLogAdapter.validatedConversationID(conversationID),
              !mainTranscriptPath.isEmpty
        else { return nil }
        guard let brainRange = mainTranscriptPath.range(of: "/brain/", options: .backwards) else {
            return nil
        }
        let brainRoot = String(mainTranscriptPath[..<brainRange.upperBound])
        return "\(brainRoot)\(validID)/.system_generated/logs/transcript.jsonl"
    }

    private func parseStringArrayArg(_ raw: Any?) -> [String] {
        if let arr = raw as? [String] {
            return arr.compactMap { AdapterJSON.unquoteJSONString($0) }
        }
        if let parsed = AdapterJSON.parseEmbeddedJSON(raw) as? [String] {
            return parsed.compactMap { AdapterJSON.unquoteJSONString($0) }
        }
        return []
    }

    /// String-aware balanced-delimiter JSON scanner that correctly handles nested braces/brackets
    /// and escaped quotes inside JSON string literals.
    private static func extractBalancedJSON(
        in text: Substring,
        open: Character,
        close: Character
    ) -> (json: String, endIndex: String.Index)? {
        guard let startIndex = text.firstIndex(of: open) else { return nil }

        var depth = 0
        var inString = false
        var escaped = false
        var idx = startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == open {
                    depth += 1
                } else if ch == close {
                    depth -= 1
                    if depth == 0 {
                        let next = text.index(after: idx)
                        return (String(text[startIndex ... idx]), next)
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func value(
        after marker: String,
        upTo isEnd: (Character) -> Bool,
        in content: String
    ) -> String? {
        guard let start = content.range(of: marker)?.upperBound else { return nil }
        let value = content[start...].prefix { !isEnd($0) }
        return value.isEmpty ? nil : String(value)
    }

    private static func extractMessageContentBody(from content: String) -> String? {
        if let range = content.range(of: "content=") {
            let body = String(content[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return body.isEmpty ? nil : body
        }
        return nil
    }
}

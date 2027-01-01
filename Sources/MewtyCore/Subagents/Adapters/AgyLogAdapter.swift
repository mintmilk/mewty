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

    private let ownOpenPaths: @Sendable (pid_t) -> [String]
    private let otherInstancesOpenPaths: @Sendable (pid_t) -> [String]

    public init() {
        self.init(
            ownOpenPaths: ProcessInspector.openPaths(pid:),
            otherInstancesOpenPaths: { pid in
                ProcessInspector.otherInstances(of: pid).flatMap(ProcessInspector.openPaths)
            }
        )
    }

    init(openPaths: @escaping OpenPaths) {
        self.init(
            ownOpenPaths: { openPaths($0).own },
            otherInstancesOpenPaths: { openPaths($0).others }
        )
    }

    init(
        ownOpenPaths: @escaping @Sendable (pid_t) -> [String],
        otherInstancesOpenPaths: @escaping @Sendable (pid_t) -> [String]
    ) {
        self.ownOpenPaths = ownOpenPaths
        self.otherInstancesOpenPaths = otherInstancesOpenPaths
    }

    public func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser {
        AgySessionParser(mainTranscriptPath: mainTranscriptPath)
    }

    public func makeSubagentLineParser(
        subagentID: String,
        transcriptPath: String
    ) -> @Sendable (String) -> [LogStreamEvent] {
        let parser = AgySessionParser(mainTranscriptPath: transcriptPath)
        return { line in
            parser.parseSubagentLine(line, subagentID: subagentID)
        }
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        AgySessionParser(mainTranscriptPath: transcriptPath)
            .parseSubagentLine(line, subagentID: subagentID)
    }

    public func currentTranscript(context: TranscriptDiscoveryContext) -> CurrentTranscript {
        guard let agentPID = context.agentPID else { return .unknown }
        let agyHome = context.agentDirectory
        let brainDir = agyHome.appendingPathComponent("brain", isDirectory: true)
        var filter = TranscriptFilter(context, maxAge: Self.maxTranscriptAge)

        // Inspect only this process's own open descriptors first. Skip the full-system
        // `PROC_ALL_PIDS` scan of other Agy instances when this process has no main transcript open
        // or is still on its already-recorded session ID.
        let ownCandidates = Self.transcripts(ofConversationsIn: ownOpenPaths(agentPID), brainDir: brainDir)
            .filter { !filter.isOccupied($0) && Self.isMainTranscript($0) }
        guard let latestOwn = ownCandidates.max(by: { Self.modificationDate($0) < Self.modificationDate($1) }),
              let latestCID = sessionID(forMainTranscriptPath: latestOwn.path)
        else {
            return .unknown
        }

        if context.isExactSessionID, let existingID = context.sessionID, existingID == latestCID {
            return .at(path: latestOwn.path, sessionID: latestCID)
        }

        filter.excludeOccupied(Self.transcripts(ofConversationsIn: otherInstancesOpenPaths(agentPID), brainDir: brainDir))
        let unoccupied = ownCandidates.filter { !filter.isOccupied($0) }
        guard let latest = unoccupied.max(by: { Self.modificationDate($0) < Self.modificationDate($1) }),
              let cid = sessionID(forMainTranscriptPath: latest.path)
        else {
            return .unknown
        }
        return .at(path: latest.path, sessionID: cid)
    }

    public func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL? {
        let agyHome = context.agentDirectory
        let brainDir = agyHome.appendingPathComponent("brain", isDirectory: true)

        var filter = TranscriptFilter(context, maxAge: Self.maxTranscriptAge)
        var didLoadOtherInstances = false
        func excludeOtherInstancesIfNeeded() {
            guard !didLoadOtherInstances, let pid = context.agentPID else { return }
            didLoadOtherInstances = true
            filter.excludeOccupied(Self.transcripts(ofConversationsIn: otherInstancesOpenPaths(pid), brainDir: brainDir))
        }

        // Tier 0: Exact conversation ID match (from CLI `-r <uuid>` / `--conversation <id>`).
        // May recover a file this tab previously left, must never steal one occupied by another
        // tab or process, and must NEVER fall back to directory/time guessing if missing or occupied.
        if context.isExactSessionID {
            guard let explicitID = Self.validatedConversationID(context.sessionID) else { return nil }
            let direct = Self.transcriptURL(forConversationID: explicitID, agyHome: agyHome)
            guard FileManager.default.fileExists(atPath: direct.path), !filter.isOccupied(direct) else {
                return nil
            }
            excludeOtherInstancesIfNeeded()
            return filter.isOccupied(direct) ? nil : direct
        }

        // Tier 1: The conversation the process itself has open (authoritative across parallel
        // Agy processes in the same workspace).
        if let pid = context.agentPID {
            let ownCandidates = Self.transcripts(ofConversationsIn: ownOpenPaths(pid), brainDir: brainDir)
                .filter { !filter.isOccupied($0) && Self.isMainTranscript($0) }
            if !ownCandidates.isEmpty {
                excludeOtherInstancesIfNeeded()
                let ownTranscripts = ownCandidates.filter { !filter.isOccupied($0) }
                if let latest = ownTranscripts.max(by: { Self.modificationDate($0) < Self.modificationDate($1) }) {
                    return latest
                }
            }
        }

        let workingDirectories = PathUtils.spellings(of: context.workingDirectory)
        guard !workingDirectories.isEmpty else { return nil }
        excludeOtherInstancesIfNeeded()

        // Tier 2: Tail `~/.gemini/antigravity-cli/history.jsonl` (written immediately on every
        // submitted prompt with exact `workspace` + `conversationId`, even when the transcript
        // itself never mentions the workspace path in its text).
        if let fromHistory = Self.discoverFromHistoryJSONL(
            historyURL: agyHome.appendingPathComponent("history.jsonl"),
            agyHome: agyHome,
            workingDirectories: workingDirectories,
            filter: filter
        ) {
            return fromHistory
        }

        // Tier 3: Read-only query against `~/.gemini/antigravity-cli/conversation_summaries.db`
        // (covers resumed or newly created conversations with authoritative `workspace_uris`
        // and top-level `parent_conversation_id` / `non_top_level` columns).
        if let fromSummaries = Self.discoverFromConversationSummariesDB(
            dbURL: agyHome.appendingPathComponent("conversation_summaries.db"),
            agyHome: agyHome,
            workingDirectories: workingDirectories,
            filter: filter
        ) {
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
            return filter.modificationDate(of: transcript).map { (transcript, $0) }
        }
        .sorted { $0.date > $1.date }

        for candidate in candidates.prefix(20) {
            if Self.isEligibleMainTranscript(candidate.url, workingDirectories: workingDirectories) {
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
        readSessionTitleLookups(forMainTranscriptPaths: [mainPath])[mainPath]
    }

    public func readSessionTitleLookups(forMainTranscriptPaths mainPaths: [String]) -> [String: SessionTitleLookup] {
        var groupedByDB: [String: [String: [String]]] = [:]
        for mainPath in mainPaths {
            guard let ctx = Self.conversationContext(fromMainTranscriptPath: mainPath) else { continue }
            let dbPath = ctx.agyHome.appendingPathComponent("conversation_summaries.db").path
            groupedByDB[dbPath, default: [:]][ctx.conversationID, default: []].append(mainPath)
        }
        guard !groupedByDB.isEmpty else { return [:] }

        var results: [String: SessionTitleLookup] = [:]
        results.reserveCapacity(mainPaths.count)

        for (dbPath, pathsByCID) in groupedByDB {
            let allCIDs = Array(pathsByCID.keys)
            SQLiteReadOnly.withDatabase(atPath: dbPath) { db in
                // Chunk IN clauses safely below SQLite's default parameter limit (999).
                let chunkSize = 400
                var start = 0
                while start < allCIDs.count {
                    let end = min(start + chunkSize, allCIDs.count)
                    let chunk = Array(allCIDs[start ..< end])
                    start = end

                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    let query = """
                    SELECT conversation_id, title, preview
                    FROM conversation_summaries
                    WHERE conversation_id IN (\(placeholders))
                    """
                    SQLiteReadOnly.withStatement(db: db, sql: query) { stmt in
                        for (offset, cid) in chunk.enumerated() {
                            guard SQLiteReadOnly.bindText(stmt, index: Int32(offset + 1), value: cid) else {
                                return
                            }
                        }
                        while sqlite3_step(stmt) == SQLITE_ROW {
                            guard let cid = SQLiteReadOnly.columnString(stmt, index: 0),
                                  let targetPaths = pathsByCID[cid]
                            else { continue }

                            let lookup: SessionTitleLookup?
                            if let rawTitle = SQLiteReadOnly.columnString(stmt, index: 1),
                               let cleaned = AdapterJSON.compactSummary(rawTitle, maxLength: 120)
                            {
                                lookup = SessionTitleLookup(title: cleaned, isProvisional: false)
                            } else if let rawPreview = SQLiteReadOnly.columnString(stmt, index: 2),
                                      let cleaned = AdapterJSON.compactSummary(rawPreview, maxLength: 120)
                            {
                                lookup = SessionTitleLookup(title: cleaned, isProvisional: true)
                            } else {
                                lookup = nil
                            }

                            if let lookup {
                                for path in targetPaths {
                                    results[path] = lookup
                                }
                            }
                        }
                    }
                }
            }
        }
        return results
    }

    public func sessionTitleWatchPaths(forMainTranscriptPath mainPath: String) -> [String] {
        guard let ctx = Self.conversationContext(fromMainTranscriptPath: mainPath) else {
            return []
        }
        let dbPath = ctx.agyHome.appendingPathComponent("conversation_summaries.db").path
        return [dbPath, dbPath + "-wal"]
    }

    // MARK: - Authoritative Agy Discovery Helpers

    private static let maxTranscriptAge: TimeInterval = 60 * 60 * 24 * 3
    private static let historyTailReadBytes = 128 * 1024

    private static func discoverFromHistoryJSONL(
        historyURL: URL,
        agyHome: URL,
        workingDirectories: [String],
        filter: TranscriptFilter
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
                  let workspace = AdapterJSON.pathString(obj["workspace"])
            else { continue }

            // `history.jsonl` is chronologically ordered; once timestamps fall before our cutoff
            // (with a small 5s clock skew buffer) we can stop scanning older entries.
            if let entryDate = AdapterJSON.parseTimestamp(obj["timestamp"]),
               entryDate < filter.oldestModification.addingTimeInterval(-5.0)
            {
                break
            }

            guard matchesWorkspacePath(workspace, against: workingDirectories) else { continue }
            guard checkedConversationIDs.insert(cid).inserted else { continue }

            let transcriptURL = transcriptURL(forConversationID: cid, agyHome: agyHome)
            if filter.modificationDate(of: transcriptURL) != nil, isMainTranscript(transcriptURL) {
                return transcriptURL
            }
        }
        return nil
    }

    private static func discoverFromConversationSummariesDB(
        dbURL: URL,
        agyHome: URL,
        workingDirectories: [String],
        filter: TranscriptFilter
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
                          workspaceURIsMatch(urisRaw, against: workingDirectories)
                    else { continue }

                    let transcriptURL = transcriptURL(forConversationID: cid, agyHome: agyHome)
                    // Tier 3 already filters top-level main conversations via SQLite schema
                    // (`parent_conversation_id = '' AND non_top_level = 0`), so verify file
                    // eligibility directly without fragile transcript text heuristics.
                    if filter.modificationDate(of: transcriptURL) != nil {
                        return transcriptURL
                    }
                }
                return nil
            }
        }
    }

    private static func matchesWorkspacePath(_ workspace: String, against workingDirectories: [String]) -> Bool {
        PathUtils.spellings(of: workspace).contains(where: workingDirectories.contains)
    }

    private static func workspaceURIsMatch(_ rawJSON: String, against workingDirectories: [String]) -> Bool {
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
            if matchesWorkspacePath(path, against: workingDirectories) {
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

    /// Whether this is something the agent is about to answer: a request, a message from another
    /// agent or background task, or a Stop hook blocking termination so the agent keeps working.
    fileprivate static func opensTurn(_ record: [String: Any]) -> Bool {
        switch record["type"] as? String {
        case "USER_INPUT":
            true
        case "SYSTEM_MESSAGE":
            (record["content"] as? String).map {
                $0.contains("[Message]") || $0.contains("Stop hook blocked")
            } ?? false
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
        return workingDirectories.contains { containsWorkspacePath($0, in: prefixText) }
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
    /// A subagent that was asked for and has no conversation yet.
    private struct RequestedSubagent {
        let temporaryID: String
        let name: String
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

    let agentKind: AgentKind = .agy
    let mainTranscriptPath: String

    /// The `invoke_subagent` calls of the latest response that have no result yet, each with the
    /// subagents it asked for. Results do not name their call, but they come in the order of the
    /// calls and before the next response.
    private var unansweredInvocations: [[RequestedSubagent]] = []
    /// The names of the workers that were added to the swarm together.
    private var swarmGroups: [String: [String]] = [:]
    /// The ID of each worker in the swarm by its name, which serves as the ID until the swarm tells
    /// the worker's conversation.
    private var swarmWorkerIDs: [String: String] = [:]
    private enum TimerCancelCondition: Equatable {
        case never
        case any
        case sender(String)
    }

    private enum BackgroundTaskKind: Equatable {
        case command
        case oneShotTimer(condition: TimerCancelCondition)
        case cron(maxIterations: Int?)
    }

    private var knownSubagentIDs: Set<String> = []
    private var pendingSchedules: [BackgroundTaskKind] = []
    private var trackedBackgroundTasks: [String: BackgroundTaskKind] = [:]
    /// `true` after a manual `/compact` `USER_INPUT` until its `CHECKPOINT` completes or another
    /// turn begins, distinguishing standalone `/compact` (no subsequent `PLANNER_RESPONSE`) from
    /// mid-turn auto-compaction checkpoints.
    private var pendingManualCompact = false
    private var sequence: Int = 0

    init(mainTranscriptPath: String) {
        self.mainTranscriptPath = mainTranscriptPath
    }

    func parseMainTranscriptLine(_ line: String) -> [LogStreamEvent] {
        let mayContainSubagent = line.contains("PLANNER_RESPONSE")
            || line.contains("GENERIC")
            || line.contains("USER_INPUT")
            || line.contains("SYSTEM_MESSAGE")
            || line.contains("ERROR_MESSAGE")
            || line.contains("CHECKPOINT")
            || line.contains("functionCall")
        let mayContainPrompt = line.contains("\"role\"") || line.contains("USER_REQUEST")
        guard mayContainSubagent || mayContainPrompt else { return [] }

        guard let obj = AdapterJSON.parseObject(line) else { return [] }
        let timestamp = AdapterJSON.parseTimestamp(obj["created_at"] ?? obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        let extractedPrompt = AgyLogAdapter.prompt(in: obj)
        if let prompt = extractedPrompt {
            events.append(.userPrompt(prompt))
        }

        if let type = AdapterJSON.string(obj["type"]) {
            switch type {
            case "PLANNER_RESPONSE":
                pendingManualCompact = false
                events.append(contentsOf: endUnansweredInvocations(timestamp: timestamp))
                pendingSchedules.removeAll()
                let parsed = AgyLogAdapter.inspectPlannerResponse(obj)
                let upperStatus = parsed.status?.uppercased()
                if upperStatus == "CANCELED" || upperStatus == "CANCELLED" || upperStatus == "ABORTED" {
                    events.append(.sessionTurnCancelled)
                } else if upperStatus == "ERROR" || upperStatus == "FAILED" {
                    // Agy retries stream/API errors automatically before giving up; let the
                    // screen confirm whether retrying continues or the turn stopped on error.
                    events.append(.sessionRequestFailed)
                } else if parsed.toolCalls.isEmpty {
                    if upperStatus == "DONE" {
                        events.append(.sessionStatus(.idle))
                    }
                } else {
                    for call in parsed.toolCalls {
                        switch call.name {
                        case "invoke_subagent":
                            events.append(contentsOf: recordInvocation(
                                callID: nil,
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
                                swarmWorkerIDs.removeAll()
                                events.append(.subagentMarkAllFinished(timestamp))
                            } else if action == "kill" {
                                for cid in parseStringArrayArg(call.args["ConversationIds"]) {
                                    events.append(.subagentUpsert(.finished(id: cid, timestamp: timestamp)))
                                }
                            }

                        case "schedule", "manage_task":
                            events.append(contentsOf: handleBackgroundTaskToolCall(
                                name: call.name,
                                args: call.args,
                                timestamp: timestamp
                            ))

                        default:
                            break
                        }
                    }
                    events.append(.sessionStatus(parsed.asksUser ? .waitingInput : .running))
                }

            case "CHECKPOINT":
                guard pendingManualCompact else { break }
                switch AdapterJSON.string(obj["status"])?.uppercased() {
                case "DONE":
                    pendingManualCompact = false
                    events.append(.sessionStatus(.idle))
                case "CANCELED", "CANCELLED", "ABORTED":
                    pendingManualCompact = false
                    events.append(.sessionTurnCancelled)
                case "ERROR", "FAILED":
                    pendingManualCompact = false
                    events.append(.sessionRequestFailed)
                default:
                    break
                }

            case "ERROR_MESSAGE":
                // Written on each failed API attempt (e.g. `API error (attempt 1..4)`). Agy may
                // retry automatically, or stop after the last attempt.
                events.append(.sessionRequestFailed)

            case "GENERIC", "USER_INPUT", "SYSTEM_MESSAGE":
                let upperStatus = AdapterJSON.string(obj["status"])?.uppercased()
                if let content = obj["content"] as? String {
                    if type == "GENERIC" {
                        let result = Self.toolResultBody(of: content)
                        events.append(contentsOf: parseCreatedSubagents(result, timestamp: timestamp))
                        events.append(contentsOf: parseAddedSwarmWorker(result, timestamp: timestamp))
                        events.append(contentsOf: parseBackgroundTaskToolResult(result, timestamp: timestamp))
                    }
                    events.append(contentsOf: parseGenericContent(content, recordType: type, timestamp: timestamp))
                }
                if type == "GENERIC", upperStatus == "CANCELED" || upperStatus == "CANCELLED" {
                    // User cancelled the active tool / `ask_question` step (`Step was canceled`),
                    // ending the turn without a subsequent `PLANNER_RESPONSE`.
                    pendingManualCompact = false
                    events.append(.sessionTurnCancelled)
                } else if AgyLogAdapter.opensTurn(obj) {
                    if type == "USER_INPUT" {
                        pendingManualCompact = Self.isCompactCommand(extractedPrompt?.text)
                    } else {
                        pendingManualCompact = false
                    }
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
                    events.append(contentsOf: recordInvocation(
                        callID: AdapterJSON.string(fc["id"]),
                        args: args,
                        timestamp: timestamp
                    ))
                }
            }
        }

        return events
    }

    /// Parses one JSONL line from a child subagent's own `transcript.jsonl`, reusing the same
    /// background-task / timer tracking state machine as main sessions so an interim
    /// `PLANNER_RESPONSE(DONE)` while awaiting a background script or timer never marks the
    /// subagent finished.
    func parseSubagentLine(_ line: String, subagentID: String) -> [LogStreamEvent] {
        guard line.contains("PLANNER_RESPONSE")
            || line.contains("GENERIC")
            || line.contains("USER_INPUT")
            || line.contains("SYSTEM_MESSAGE"),
            let obj = AdapterJSON.parseObject(line),
            let type = AdapterJSON.string(obj["type"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["created_at"] ?? obj["timestamp"]) ?? Date()

        switch type {
        case "USER_INPUT", "SYSTEM_MESSAGE":
            if let content = obj["content"] as? String {
                let genericEvents = parseGenericContent(content, recordType: type, timestamp: timestamp)
                if genericEvents.contains(where: {
                    if case .subagentMarkAllFinished = $0 { return true }
                    return false
                }) {
                    return [.subagentUpsert(.finished(
                        id: subagentID,
                        transcriptPath: mainTranscriptPath,
                        timestamp: timestamp
                    ))]
                }
            }
            // Every run opens with a message to the subagent, also one that resumes it.
            if AgyLogAdapter.opensTurn(obj) {
                return [.subagentUpsert(.started(
                    id: subagentID,
                    transcriptPath: mainTranscriptPath,
                    timestamp: timestamp
                ))]
            }
            return []

        case "GENERIC":
            if let content = obj["content"] as? String {
                let result = Self.toolResultBody(of: content)
                let bgEvents = parseBackgroundTaskToolResult(result, timestamp: timestamp)
                if case let .backgroundTaskUpsert(update) = bgEvents.first,
                   !update.isFinished,
                   let summary = update.summary
                {
                    return [.subagentUpsert(.activity(
                        id: subagentID,
                        activity: summary,
                        transcriptPath: mainTranscriptPath,
                        timestamp: timestamp
                    ))]
                }
            }
            let upperStatus = AdapterJSON.string(obj["status"])?.uppercased()
            if upperStatus == "CANCELED" || upperStatus == "CANCELLED" {
                return [.subagentUpsert(.finished(
                    id: subagentID,
                    isError: false,
                    transcriptPath: mainTranscriptPath,
                    timestamp: timestamp
                ))]
            }
            return []

        case "PLANNER_RESPONSE":
            pendingSchedules.removeAll()
            let parsed = AgyLogAdapter.inspectPlannerResponse(obj)
            if parsed.toolCalls.isEmpty {
                switch parsed.status?.uppercased() {
                case "DONE":
                    guard trackedBackgroundTasks.isEmpty else { return [] }
                    return [.subagentUpsert(.finished(
                        id: subagentID,
                        transcriptPath: mainTranscriptPath,
                        timestamp: timestamp
                    ))]
                case "CANCELED", "CANCELLED", "ABORTED":
                    return [.subagentUpsert(.finished(
                        id: subagentID,
                        isError: false,
                        transcriptPath: mainTranscriptPath,
                        timestamp: timestamp
                    ))]
                default:
                    return []
                }
            }

            for call in parsed.toolCalls {
                _ = handleBackgroundTaskToolCall(name: call.name, args: call.args, timestamp: timestamp)
            }

            if parsed.asksUser {
                return [.subagentUpsert(.waitingInput(
                    id: subagentID,
                    activity: "Waiting for input",
                    transcriptPath: mainTranscriptPath,
                    timestamp: timestamp
                ))]
            }
            return [.subagentUpsert(.activity(
                id: subagentID,
                activity: parsed.latestToolName,
                transcriptPath: mainTranscriptPath,
                timestamp: timestamp
            ))]

        default:
            return []
        }
    }

    // MARK: - Private Helpers

    private static func isCompactCommand(_ text: String?) -> Bool {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty
        else { return false }
        return trimmed == "/compact" || trimmed.hasPrefix("/compact ")
    }

    private func handleBackgroundTaskToolCall(
        name: String,
        args: [String: Any],
        timestamp: Date
    ) -> [LogStreamEvent] {
        switch name {
        case "schedule":
            if let spec = Self.parseScheduleSpec(args: args) {
                pendingSchedules.append(spec)
            }
            return []

        case "manage_task":
            let action = AdapterJSON.unquoteJSONString(args["Action"])?.lowercased()
            if action == "kill",
               let taskID = AdapterJSON.unquoteJSONString(args["TaskId"]),
               !taskID.isEmpty
            {
                trackedBackgroundTasks.removeValue(forKey: taskID)
                return [.backgroundTaskUpsert(.finished(id: taskID, timestamp: timestamp))]
            }
            return []

        default:
            return []
        }
    }

    private func nextSequenceID(prefix: String) -> String {
        sequence += 1
        return "\(prefix)-\(sequence)"
    }

    // MARK: - Invoked Subagents

    private func recordInvocation(callID: String?, args: [String: Any], timestamp: Date) -> [LogStreamEvent] {
        let requests = Self.requestedSubagents(in: args).enumerated().map { index, request in
            let callID = index == 0 ? callID : callID.map { "\($0)-\(index + 1)" }
            return RequestedSubagent(
                temporaryID: callID ?? nextSequenceID(prefix: "agy-sub"),
                name: AdapterJSON.unquoteJSONString(request["Role"])
                    ?? AdapterJSON.unquoteJSONString(request["TypeName"])
                    ?? "Subagent",
                task: AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(request["Prompt"]))
            )
        }
        unansweredInvocations.append(requests)
        return requests.map {
            .subagentUpsert(.started(id: $0.temporaryID, name: $0.name, task: $0.task, timestamp: timestamp))
        }
    }

    /// The arguments of each subagent a call asks for: its own ones, or a list of them. The log cuts
    /// long arguments off, so the end of the list may be missing.
    private static func requestedSubagents(in args: [String: Any]) -> [[String: Any]] {
        if let list = args["Subagents"] as? [[String: Any]], !list.isEmpty { return list }
        guard let list = AdapterJSON.unquoteJSONString(args["Subagents"]) else { return [args] }
        let requests = jsonObjects(in: list[...])
        return requests.isEmpty ? [args] : requests
    }

    /// `Created the following subagent:` and an object with the subagent's conversation, or several
    /// objects if one call asked for several subagents.
    private func parseCreatedSubagents(_ result: Substring, timestamp: Date) -> [LogStreamEvent] {
        guard !unansweredInvocations.isEmpty, result.hasPrefix("Created the following subagent") else { return [] }
        let ids = Self.jsonObjects(in: result).compactMap { AdapterJSON.string($0["conversationId"]) }
        guard !ids.isEmpty else { return [] }

        let requests = unansweredInvocations.removeFirst()
        let created: [LogStreamEvent] = ids.enumerated().map { index, id in
            let request = index < requests.count ? requests[index] : nil
            knownSubagentIDs.insert(id)
            return .subagentUpsert(.started(
                id: id,
                aliasIDs: request.map { [$0.temporaryID] } ?? [],
                name: request?.name ?? "Subagent",
                task: request?.task,
                transcriptPath: siblingTranscriptPath(forConversationID: id),
                timestamp: timestamp
            ))
        }
        return created + Self.end(requests.dropFirst(ids.count), timestamp: timestamp)
    }

    /// Ends the subagents that were asked for but not created, for instance because the call failed.
    private func endUnansweredInvocations(timestamp: Date) -> [LogStreamEvent] {
        defer { unansweredInvocations.removeAll() }
        return unansweredInvocations.flatMap { Self.end($0[...], timestamp: timestamp) }
    }

    private static func end(_ requests: ArraySlice<RequestedSubagent>, timestamp: Date) -> [LogStreamEvent] {
        requests.map { .subagentUpsert(.finished(id: $0.temporaryID, timestamp: timestamp)) }
    }

    // MARK: - Swarm

    private func parseSwarmToolCall(args: [String: Any], timestamp: Date) -> [LogStreamEvent] {
        guard let action = AdapterJSON.unquoteJSONString(args["action"])?.lowercased(),
              let baseName = AdapterJSON.unquoteJSONString(args["name"])
        else { return [] }

        switch action {
        case "add":
            let brief = AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(args["brief"]))
            let tasks = parseStringArrayArg(args["tasks"])
            let workers: [(name: String, task: String?)]
            if !tasks.isEmpty {
                workers = tasks.enumerated().map { index, task in
                    ("\(baseName)-\(index + 1)", AdapterJSON.compactSummary(task) ?? brief)
                }
            } else if let count = AdapterJSON.int(args["n"]), count > 1 {
                workers = (1 ... min(count, 64)).map { ("\(baseName)-\($0)", brief) }
            } else {
                workers = [(baseName, brief)]
            }
            registerSwarmGroup(baseName: baseName, workerNames: workers.map(\.name))
            return workers.map { worker in
                .subagentUpsert(.started(
                    id: addSwarmWorker(named: worker.name),
                    name: worker.name,
                    task: worker.task,
                    timestamp: timestamp
                ))
            }

        case "kill":
            if baseName.lowercased() == "all" {
                swarmGroups.removeAll()
                swarmWorkerIDs.removeAll()
                return [.subagentMarkAllFinished(timestamp)]
            }
            if let workers = swarmGroups.removeValue(forKey: baseName), !workers.isEmpty {
                return workers.map { worker in
                    .subagentUpsert(.finished(id: removeSwarmWorker(named: worker), timestamp: timestamp))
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
            return [.subagentUpsert(.finished(id: removeSwarmWorker(named: baseName), timestamp: timestamp))]

        default:
            return []
        }
    }

    private func registerSwarmGroup(baseName: String, workerNames: [String]) {
        var existing = swarmGroups[baseName] ?? []
        for name in workerNames where !existing.contains(name) {
            existing.append(name)
        }
        swarmGroups[baseName] = existing
    }

    private func addSwarmWorker(named name: String) -> String {
        if let id = swarmWorkerIDs[name] { return id }
        // The name alone would still mean an earlier worker that had it.
        let id = knownSubagentIDs.contains(name) ? nextSequenceID(prefix: name) : name
        knownSubagentIDs.insert(id)
        swarmWorkerIDs[name] = id
        return id
    }

    private func removeSwarmWorker(named name: String) -> String {
        swarmWorkerIDs.removeValue(forKey: name) ?? name
    }

    /// `{"conversation_id":...,"name":...,"status":"added",...}`, the result of adding a worker.
    private func parseAddedSwarmWorker(_ result: Substring, timestamp: Date) -> [LogStreamEvent] {
        guard !swarmWorkerIDs.isEmpty, result.hasPrefix("{"),
              let object = AdapterJSON.parseObject(String(result)),
              let name = AdapterJSON.string(object["name"]),
              let id = AdapterJSON.string(object["conversation_id"]),
              let currentID = swarmWorkerIDs[name], currentID != id
        else { return [] }

        swarmWorkerIDs[name] = id
        knownSubagentIDs.insert(id)
        return [.subagentUpsert(.started(
            id: id,
            aliasIDs: [currentID],
            name: name,
            transcriptPath: siblingTranscriptPath(forConversationID: id),
            timestamp: timestamp
        ))]
    }

    // MARK: - Background Tasks

    private static let backgroundTaskStartedPrefix = "Tool is running as a background task with task id:"
    private static let noBackgroundTasksPrefix = "No background tasks are currently running."
    private static let backgroundTaskTerminalCues: [String] = [
        "finished with result:",
        "was canceled with result:",
        "was cancelled with result:",
        "failed with result:",
    ]

    /// Parses `GENERIC` tool outputs about Agy background scripts / timers (`run_command` async
    /// handoff, `schedule`, and `manage_task` `list`/`status`/`kill`). Anchored strictly to the
    /// start of the tool result body so reading source/log files mentioning these phrases never
    /// creates phantom tasks.
    private func parseBackgroundTaskToolResult(_ result: Substring, timestamp: Date) -> [LogStreamEvent] {
        // 1. `Tool is running as a background task with task id: <conv>/task-<N>\nTask Description: ...`
        if result.hasPrefix(Self.backgroundTaskStartedPrefix) {
            let afterPrefix = result.dropFirst(Self.backgroundTaskStartedPrefix.count)
            let rawID = afterPrefix.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawID.isEmpty else { return [] }
            let description = Self.extractTaskDescription(from: afterPrefix)
            trackedBackgroundTasks[rawID] = consumeBackgroundTaskKind(forDescription: description)
            return [.backgroundTaskUpsert(.started(
                id: rawID,
                summary: description,
                timestamp: timestamp
            ))]
        }

        // 2. `No background tasks are currently running.` (`manage_task(Action: "list")`)
        if result.hasPrefix(Self.noBackgroundTasksPrefix) {
            trackedBackgroundTasks.removeAll()
            return [.backgroundTaskSyncActive([], timestamp)]
        }

        // 3. `You have N background task(s) currently running:\n[{"taskId":...,"toolSummary":...}]`
        if result.hasPrefix("You have "),
           let marker = result.range(of: "background task(s) currently running:")
        {
            let tail = result[marker.upperBound...]
            if let extracted = Self.extractBalancedJSON(in: tail, open: "[", close: "]"),
               let data = extracted.json.data(using: .utf8),
               let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            {
                var nextTracked: [String: BackgroundTaskKind] = [:]
                let active: [BackgroundTaskUpdate] = array.compactMap { item in
                    guard let taskID = AdapterJSON.string(item["taskId"]) else { return nil }
                    let rawDescription = AdapterJSON.string(item["description"])
                    let summary = AdapterJSON.compactSummary(
                        AdapterJSON.firstString(in: item, keys: ["toolSummary", "description"]),
                        maxLength: 72
                    )
                    nextTracked[taskID] = trackedBackgroundTasks[taskID]
                        ?? Self.inferredBackgroundTaskKind(fromDescription: rawDescription ?? summary)
                    return .started(id: taskID, summary: summary, timestamp: timestamp)
                }
                trackedBackgroundTasks = nextTracked
                return [.backgroundTaskSyncActive(active, timestamp)]
            }
        }

        // 4. `Task "<taskID>" cancelled.` / `canceled.` / `is not running ...` (`manage_task(Action: "kill")`)
        if result.hasPrefix("Task \"") {
            let rest = result.dropFirst("Task \"".count)
            if let closingQuote = rest.firstIndex(of: "\"") {
                let taskID = String(rest[..<closingQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
                let suffix = rest[rest.index(after: closingQuote)...]
                    .prefix { !$0.isNewline }
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if !taskID.isEmpty,
                   suffix.hasPrefix("cancelled")
                   || suffix.hasPrefix("canceled")
                   || suffix.hasPrefix("is not running")
                {
                    trackedBackgroundTasks.removeValue(forKey: taskID)
                    return [.backgroundTaskUpsert(.finished(id: taskID, timestamp: timestamp))]
                }
            }
        }

        // 5. `Task: <taskID>\nStatus: RUNNING|DONE|...` (`manage_task(Action: "status")`)
        if result.hasPrefix("Task: "),
           let statusStart = result.range(of: "\nStatus:")
        {
            let taskID = result.dropFirst("Task: ".count)
                .prefix { !$0.isNewline }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawStatus = result[statusStart.upperBound...]
                .prefix { !$0.isNewline }
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !taskID.isEmpty, !rawStatus.isEmpty else { return [] }
            switch rawStatus {
            case "running", "pending", "in_progress":
                if trackedBackgroundTasks[taskID] == nil {
                    trackedBackgroundTasks[taskID] = .command
                }
                return [.backgroundTaskUpsert(.started(id: taskID, timestamp: timestamp))]
            case "done", "completed", "finished", "failed", "error", "cancelled", "canceled":
                trackedBackgroundTasks.removeValue(forKey: taskID)
                return [.backgroundTaskUpsert(.finished(id: taskID, timestamp: timestamp))]
            default:
                return []
            }
        }

        return []
    }

    private static func parseScheduleSpec(args: [String: Any]) -> BackgroundTaskKind? {
        if args["DurationSeconds"] != nil {
            let rawCondition = AdapterJSON.unquoteJSONString(args["TimerCondition"])
            let condition: TimerCancelCondition = if let rawCondition, !rawCondition.isEmpty {
                switch rawCondition.lowercased() {
                case "never": .never
                case "any": .any
                default: .sender(rawCondition)
                }
            } else {
                .never
            }
            return .oneShotTimer(condition: condition)
        }
        if args["CronExpression"] != nil {
            return .cron(maxIterations: AdapterJSON.int(args["MaxIterations"]))
        }
        return nil
    }

    private func consumeBackgroundTaskKind(forDescription description: String?) -> BackgroundTaskKind {
        let inferred = Self.inferredBackgroundTaskKind(fromDescription: description)
        switch inferred {
        case .oneShotTimer:
            if let idx = pendingSchedules.firstIndex(where: {
                if case .oneShotTimer = $0 { return true }
                return false
            }) {
                return pendingSchedules.remove(at: idx)
            }
            return inferred
        case .cron:
            if let idx = pendingSchedules.firstIndex(where: {
                if case .cron = $0 { return true }
                return false
            }) {
                return pendingSchedules.remove(at: idx)
            }
            return inferred
        case .command:
            return .command
        }
    }

    private static func inferredBackgroundTaskKind(fromDescription description: String?) -> BackgroundTaskKind {
        guard let description else { return .command }
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Timer:") {
            return .oneShotTimer(condition: .never)
        }
        if trimmed.hasPrefix("Cron:") {
            return .cron(maxIterations: nil)
        }
        return .command
    }

    private static func cronIterationNumber(in messageBody: String?) -> Int? {
        guard var body = messageBody?.trimmingCharacters(in: .whitespacesAndNewlines),
              !body.isEmpty
        else { return nil }
        if body.hasSuffix("</SYSTEM_MESSAGE>") {
            body = String(body.dropLast("</SYSTEM_MESSAGE>".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard body.hasSuffix(")"),
              let marker = body.range(of: "(iteration ", options: .backwards)
        else { return nil }
        let numberText = body[marker.upperBound ..< body.index(before: body.endIndex)]
        return Int(numberText)
    }

    private static func extractTaskDescription(from text: Substring) -> String? {
        guard let marker = text.range(of: "Task Description:") else { return nil }
        let after = text[marker.upperBound...]
        let end = after.range(of: "\nTask logs are available at:")?.lowerBound ?? after.endIndex
        let raw = String(after[..<end])
        return AdapterJSON.compactSummary(raw, maxLength: 72)
    }

    // MARK: - Messages and Lists

    private func parseGenericContent(
        _ content: String,
        recordType: String,
        timestamp: Date
    ) -> [LogStreamEvent] {
        var events: [LogStreamEvent] = []

        // 1. `You have N active subagent(s):\n[{"role":...,"type":...,"conversationId":...,"state":...}]`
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
                    knownSubagentIDs.insert(cid)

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

        // 2. `Message sent to "<conversationId>".` starts another run if the last one was over.
        if let recipient = Self.value(after: "\nMessage sent to \"", upTo: { $0 == "\"" }, in: content),
           knownSubagentIDs.contains(recipient)
        {
            events.append(.subagentUpsert(.started(
                id: recipient,
                transcriptPath: siblingTranscriptPath(forConversationID: recipient),
                timestamp: timestamp
            )))
        }

        // 3. Incoming `[Message] timestamp=<date> sender=<id> ... content=<text>` from a subagent,
        //    background task (`<conv>/task-<N>`), or system restart notice.
        //    Only inspect real message envelopes (`SYSTEM_MESSAGE` / `USER_INPUT`), never `GENERIC`
        //    tool outputs (which may quote logs or source files containing `[Message]` text).
        if recordType != "GENERIC",
           content.contains("[Message]"),
           let senderID = Self.value(after: "sender=", upTo: \.isWhitespace, in: content)
        {
            let messageBody = Self.extractMessageContentBody(from: content)
            if senderID == "system",
               let body = messageBody,
               body.contains("All your subagents and background tasks have been stopped")
            {
                swarmGroups.removeAll()
                swarmWorkerIDs.removeAll()
                trackedBackgroundTasks.removeAll()
                events.append(.subagentMarkAllFinished(timestamp))
                events.append(.backgroundTaskSyncActive([], timestamp))
            } else {
                // Early cancellation of conditional one-shot timers (`TimerCondition: "any"` or
                // `<senderID>`): Agy cancels matching timers silently without writing a separate
                // task-cancellation record.
                if senderID != "system" {
                    let cancelledTimerIDs = trackedBackgroundTasks.compactMap { taskID, kind -> String? in
                        guard taskID != senderID, case let .oneShotTimer(condition) = kind else {
                            return nil
                        }
                        switch condition {
                        case .never: return nil
                        case .any: return taskID
                        case let .sender(expected): return expected == senderID ? taskID : nil
                        }
                    }.sorted()
                    for timerID in cancelledTimerIDs {
                        trackedBackgroundTasks.removeValue(forKey: timerID)
                        events.append(.backgroundTaskUpsert(.finished(id: timerID, timestamp: timestamp)))
                    }
                }

                if senderID.contains("/task-") {
                    let lowerBody = (messageBody ?? content).lowercased()
                    let hasTerminalCue = Self.backgroundTaskTerminalCues.contains(where: { lowerBody.contains($0) })
                    let taskFinished: Bool = switch trackedBackgroundTasks[senderID] {
                    case .oneShotTimer:
                        // One-shot `schedule(DurationSeconds)` timers fire once with their raw Prompt
                        // text (no `"finished with result:"` wrapper) and terminate immediately.
                        true
                    case let .cron(maxIterations):
                        if hasTerminalCue {
                            true
                        } else if let maxIterations,
                                  let iteration = Self.cronIterationNumber(in: messageBody)
                        {
                            iteration >= maxIterations
                        } else {
                            false
                        }
                    case .command, nil:
                        hasTerminalCue
                    }
                    if taskFinished {
                        trackedBackgroundTasks.removeValue(forKey: senderID)
                        events.append(.backgroundTaskUpsert(.finished(id: senderID, timestamp: timestamp)))
                    }
                } else if knownSubagentIDs.contains(senderID) {
                let sentAt = AdapterJSON.parseTimestamp(
                    Self.value(after: "[Message] timestamp=", upTo: \.isWhitespace, in: content)
                )
                let timestamp = sentAt.map { min($0, timestamp) } ?? timestamp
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
        }

        return events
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

    /// A tool's result without the lines that tell when it was created and completed.
    private static func toolResultBody(of content: String) -> Substring {
        var body = content[...]
        while true {
            let line = body.prefix { !$0.isNewline }
            guard line.endIndex < body.endIndex,
                  line.isEmpty || line.hasPrefix("Created At:") || line.hasPrefix("Completed At:")
            else { return body }
            body = body[body.index(after: line.endIndex)...]
        }
    }

    private static func jsonObjects(in text: Substring) -> [[String: Any]] {
        var objects: [[String: Any]] = []
        var rest = text
        while let next = extractBalancedJSON(in: rest, open: "{", close: "}") {
            if let object = AdapterJSON.parseObject(next.json) { objects.append(object) }
            rest = rest[next.endIndex...]
        }
        return objects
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

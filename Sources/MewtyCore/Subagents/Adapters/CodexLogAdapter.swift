import Foundation
import SQLite3

/// Log adapter for OpenAI Codex CLI transcripts (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`).
///
/// Tracks:
/// - `event_msg`: `task_started`, `task_complete`, `turn_aborted`,
///   `exec_approval_request`, `apply_patch_approval_request`, `user_message`,
///   and `collab_agent_*` / `collab_waiting_end` events.
/// - `response_item`: `function_call` (`spawn_agent` / `subagent` / `agent` / `task` /
///   `send_input` / `close_agent`), `function_call_output` correlation (including spawn failures),
///   and single-pass user prompt extraction.
public struct CodexLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .codex

    fileprivate static let spawnToolNames: Set<String> = [
        "spawn_agent", "agent", "subagent", "task", "delegate",
    ]

    public init() {}

    public func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser {
        CodexSessionParser(mainTranscriptPath: mainTranscriptPath)
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        guard line.contains("\"event_msg\""),
              let obj = AdapterJSON.parseObject(line),
              AdapterJSON.string(obj["type"]) == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              let payloadType = AdapterJSON.string(payload["type"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        switch payloadType {
        case "task_started":
            return [.subagentUpsert(.started(
                id: subagentID,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        case "exec_approval_request", "apply_patch_approval_request":
            return [.subagentUpsert(.waitingInput(
                id: subagentID,
                activity: "Waiting for approval",
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        case "task_complete", "turn_aborted":
            return [.subagentUpsert(.finished(
                id: subagentID,
                isError: payloadType == "turn_aborted",
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        default:
            return []
        }
    }

    public func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL? {
        let baseDir = Self.resolveCodexHome(context: context)
        let sessionsRoot = baseDir.appendingPathComponent("sessions", isDirectory: true)
        let canonicalTarget = AdapterJSON.canonicalPath(context.workingDirectory)
        let normalizedTarget = AdapterJSON.normalizePath(context.workingDirectory)
        let excludedCanonical = Set(
            context.excludedTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty }
        )
        let targetSessionID = context.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSessionID = (targetSessionID?.isEmpty == false)

        // Tier 0: Exact resumed session ID lookup across all YYYY/MM/DD date folders (descending).
        if hasSessionID, let sid = targetSessionID {
            let allDayDirs = Self.recentSessionDayDirectories(under: sessionsRoot, maxDirectories: 90)
            for dayDir in allDayDirs {
                guard let files = try? FileManager.default.contentsOfDirectory(
                    at: dayDir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                for file in files where file.pathExtension == "jsonl" {
                    let stem = file.deletingPathExtension().lastPathComponent
                    guard stem.hasSuffix(sid) || stem.contains(sid) else { continue }
                    if !excludedCanonical.isEmpty,
                       excludedCanonical.contains(PathUtils.canonicalPath(file.path))
                    {
                        continue
                    }
                    if Self.sessionMetaMatches(
                        url: file,
                        canonicalCwd: canonicalTarget,
                        normalizedCwd: normalizedTarget,
                        requiredSessionID: sid
                    ) {
                        return file
                    }
                }
            }
        }

        let minModDate = context.minimumModificationDate
        let minCreationDate = context.minimumCreationDate
        let dayDirs: [URL]
        if context.isResuming || (minModDate == nil && minCreationDate == nil) {
            dayDirs = Self.recentSessionDayDirectories(under: sessionsRoot, maxDirectories: 14)
        } else {
            let calendar = Calendar(identifier: .gregorian)
            let now = Date()
            dayDirs = (0 ... 2).compactMap { dayOffset -> URL? in
                guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: now) else { return nil }
                let comps = calendar.dateComponents([.year, .month, .day], from: day)
                guard let y = comps.year, let m = comps.month, let d = comps.day else { return nil }
                return sessionsRoot.appendingPathComponent(
                    String(format: "%04d/%02d/%02d", y, m, d),
                    isDirectory: true
                )
            }
        }

        var candidates: [(url: URL, date: Date)] = []
        for dayDir in dayDirs {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dayDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for file in files where file.pathExtension == "jsonl" {
                if !excludedCanonical.isEmpty {
                    let canonicalFile = PathUtils.canonicalPath(file.path)
                    if excludedCanonical.contains(canonicalFile) {
                        continue
                    }
                }
                guard let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]),
                      vals.isRegularFile == true,
                      let mod = vals.contentModificationDate
                else { continue }
                if let minModDate, mod < minModDate {
                    continue
                }
                if let minCreationDate, let created = vals.creationDate, created < minCreationDate {
                    continue
                }
                candidates.append((file, mod))
            }
        }

        // Inspect enough candidates so bursts of child subagent/guardian rollouts never crowd out
        // the main CLI rollout before `sessionMetaMatches` filters subagents.
        for candidate in candidates.sorted(by: { $0.date > $1.date }).prefix(120) {
            if Self.sessionMetaMatches(
                url: candidate.url,
                canonicalCwd: canonicalTarget,
                normalizedCwd: normalizedTarget,
                requiredSessionID: nil
            ) {
                return candidate.url
            }
        }
        return nil
    }

    private static func resolveCodexHome(context: TranscriptDiscoveryContext) -> URL {
        let trimmed = context.codexHomeDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            let expanded = PathUtils.expandTilde(trimmed, homeDirectory: context.homeDirectory)
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser
        if PathUtils.canonicalPath(context.homeDirectory.path) == PathUtils.canonicalPath(defaultHome.path),
           let envCodexHome = ProcessInfo.processInfo.environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envCodexHome.isEmpty
        {
            let expanded = PathUtils.expandTilde(envCodexHome, homeDirectory: context.homeDirectory)
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return context.homeDirectory.appendingPathComponent(".codex", isDirectory: true)
    }

    /// Walks `sessions/YYYY/MM/DD` directories newest-first up to `maxDirectories` without touching file contents.
    private static func recentSessionDayDirectories(under sessionsRoot: URL, maxDirectories: Int) -> [URL] {
        let fm = FileManager.default
        guard let years = try? fm.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        var result: [URL] = []
        for yearDir in years.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            guard yearDir.lastPathComponent.count == 4, Int(yearDir.lastPathComponent) != nil else { continue }
            guard let months = try? fm.contentsOfDirectory(at: yearDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            for monthDir in months.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                guard monthDir.lastPathComponent.count == 2, Int(monthDir.lastPathComponent) != nil else { continue }
                guard let days = try? fm.contentsOfDirectory(at: monthDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                    continue
                }
                for dayDir in days.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                    guard dayDir.lastPathComponent.count == 2, Int(dayDir.lastPathComponent) != nil else { continue }
                    result.append(dayDir)
                    if result.count >= maxDirectories {
                        return result
                    }
                }
            }
        }
        return result
    }

    /// Resolves `<codexHome>` and the Codex thread/session ID for a rollout transcript path.
    /// Extracts the UUID directly from the rollout filename first (zero disk I/O), falling back
    /// to parsing the first line of `session_meta` only for non-standard filenames.
    public static func threadContext(
        fromMainTranscriptPath mainPath: String
    ) -> (codexHome: URL, threadID: String)? {
        guard !mainPath.isEmpty,
              let sessionsRange = mainPath.range(of: "/sessions/", options: .backwards)
        else { return nil }
        let codexHomePath = String(mainPath[..<sessionsRange.lowerBound])
        guard !codexHomePath.isEmpty else { return nil }
        let codexHome = URL(fileURLWithPath: codexHomePath, isDirectory: true)

        if let id = extractThreadIDFromFilename(mainPath) ?? extractThreadIDFromSessionMeta(atPath: mainPath) {
            return (codexHome, id)
        }
        return nil
    }

    /// Reads the latest Codex thread title from `<codexHome>/session_index.jsonl`,
    /// falling back to the newest `<codexHome>/state_*.sqlite` `threads.title` column.
    public func readSessionTitle(forMainTranscriptPath mainPath: String) -> String? {
        guard let ctx = Self.threadContext(fromMainTranscriptPath: mainPath) else {
            return nil
        }

        let indexURL = ctx.codexHome.appendingPathComponent("session_index.jsonl")
        if let fromIndex = Self.readTitleFromSessionIndex(at: indexURL, threadID: ctx.threadID) {
            return fromIndex
        }
        if let dbURL = Self.latestStateSQLiteURL(in: ctx.codexHome),
           let fromDB = Self.readTitleFromStateSQLite(at: dbURL, threadID: ctx.threadID)
        {
            return fromDB
        }
        return nil
    }

    public func sessionTitleWatchPaths(forMainTranscriptPath mainPath: String) -> [String] {
        guard let ctx = Self.threadContext(fromMainTranscriptPath: mainPath) else {
            return []
        }
        var paths = [ctx.codexHome.appendingPathComponent("session_index.jsonl").path]
        if let dbURL = Self.latestStateSQLiteURL(in: ctx.codexHome) {
            paths.append(dbURL.path)
            paths.append(dbURL.path + "-wal")
        }
        return paths
    }

    private static func extractThreadIDFromSessionMeta(atPath path: String) -> String? {
        guard let firstLineData = POSIXFileReader.readFirstLine(atPath: path, maxBytes: 256 * 1024) else {
            return nil
        }
        let firstLine = String(decoding: firstLineData, as: UTF8.self)
        guard let obj = AdapterJSON.parseObject(firstLine),
              AdapterJSON.string(obj["type"]) == "session_meta",
              let payload = obj["payload"] as? [String: Any]
        else { return nil }
        return AdapterJSON.string(payload["id"])
    }

    private static func extractThreadIDFromFilename(_ path: String) -> String? {
        let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        // `rollout-YYYY-MM-DDTHH-MM-SS-<uuid>` -> take the trailing 36-char UUID if present.
        if stem.count > 36 {
            let candidate = String(stem.suffix(36))
            if UUID(uuidString: candidate) != nil {
                return candidate
            }
        }
        return nil
    }

    private static func readTitleFromSessionIndex(at url: URL, threadID: String) -> String? {
        guard let tailData = POSIXFileReader.readTail(
            atPath: url.path,
            maxBytes: 128 * 1024,
            dropLeadingPartialLine: true
        ), !tailData.isEmpty else { return nil }
        let tailText = String(decoding: tailData, as: UTF8.self)
        for rawLine in tailText.split(whereSeparator: \.isNewline).reversed() {
            let line = String(rawLine)
            guard line.contains(threadID),
                  let obj = AdapterJSON.parseObject(line),
                  AdapterJSON.string(obj["id"]) == threadID
            else { continue }
            if let name = AdapterJSON.compactSummary(
                AdapterJSON.firstString(in: obj, keys: ["thread_name", "title", "name"]),
                maxLength: 120
            ) {
                return name
            }
        }
        return nil
    }

    private static func latestStateSQLiteURL(in codexHome: URL) -> URL? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: codexHome,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        return entries
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("state_") && name.hasSuffix(".sqlite")
            }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }
            .first
    }

    private static func readTitleFromStateSQLite(at dbURL: URL, threadID: String) -> String? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 50)

        let query = "SELECT title FROM threads WHERE id = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, threadID, -1, sqliteTransient) == SQLITE_OK else {
            return nil
        }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let titlePtr = sqlite3_column_text(stmt, 0)
        else { return nil }
        return AdapterJSON.compactSummary(String(cString: titlePtr), maxLength: 120)
    }

    /// Streams the first JSONL line up to `0x0A` (capped at 256KB) before UTF-8 decoding so
    /// large `session_meta` headers (> 8KB) are never truncated mid-JSON, rejects subagent
    /// rollouts (both legacy string `"subagent"` and nested `{"subagent": ...}` objects),
    /// and matches canonical CWD (plus optional exact `requiredSessionID`).
    private static func sessionMetaMatches(
        url: URL,
        canonicalCwd: String,
        normalizedCwd: String,
        requiredSessionID: String?
    ) -> Bool {
        guard let firstLineData = POSIXFileReader.readFirstLine(
            atPath: url.path,
            maxBytes: 256 * 1024
        ) else {
            return false
        }

        let firstLine = String(decoding: firstLineData, as: UTF8.self)
        guard let obj = AdapterJSON.parseObject(firstLine),
              AdapterJSON.string(obj["type"]) == "session_meta",
              let payload = obj["payload"] as? [String: Any]
        else { return false }

        // Never bind a child subagent rollout as a main tab session transcript.
        if isSubagentSessionMeta(payload) {
            return false
        }

        if let requiredSessionID, !requiredSessionID.isEmpty {
            if let metaID = AdapterJSON.string(payload["id"]), metaID == requiredSessionID {
                return true
            }
            return false
        }

        guard let metaCwd = AdapterJSON.string(payload["cwd"]) else { return false }
        let metaCanonical = AdapterJSON.canonicalPath(metaCwd)
        let metaNormalized = AdapterJSON.normalizePath(metaCwd)
        return (!canonicalCwd.isEmpty && metaCanonical == canonicalCwd)
            || (!normalizedCwd.isEmpty && metaNormalized == normalizedCwd)
    }

    private static func isSubagentSessionMeta(_ payload: [String: Any]) -> Bool {
        if AdapterJSON.firstString(in: payload, keys: ["parent_thread_id", "parentThreadId"]) != nil
            || AdapterJSON.bool(payload["is_subagent"]) == true
        {
            return true
        }
        if let sourceStr = AdapterJSON.string(payload["source"])?.lowercased(),
           sourceStr == "subagent"
        {
            return true
        }
        if let sourceDict = payload["source"] as? [String: Any],
           sourceDict["subagent"] != nil
        {
            return true
        }
        return false
    }
}

// MARK: - Stateful Per-Session Parser

private final class CodexSessionParser: AgentSessionParser, @unchecked Sendable {
    private struct TrackedCall {
        let id: String
        var name: String?
        var task: String?
        var isAsync: Bool
    }

    let agentKind: AgentKind = .codex
    let mainTranscriptPath: String

    private var trackedCalls: [String: TrackedCall] = [:]
    private var lastEmittedUserPrompt: (preview: String, timestamp: Date)?
    private var sequence: Int = 0

    init(mainTranscriptPath: String) {
        self.mainTranscriptPath = mainTranscriptPath
    }

    func parseMainTranscriptLine(_ line: String, extractPrompts: Bool) -> [LogStreamEvent] {
        if !line.contains("\"event_msg\"") && !line.contains("\"response_item\"") {
            return []
        }

        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"]),
              let payload = obj["payload"] as? [String: Any]
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        // Single-pass user prompt extraction on the already-parsed JSON dict.
        // Codex rollouts frequently emit both `response_item` (role=user) and `event_msg`
        // (user_message) back-to-back for the exact same user turn; deduplicate pairs within 2s.
        if extractPrompts,
           let prompt = PromptTranscriptReader.extractPrompt(fromObject: obj, agentKind: .codex)
        {
            let isBackToBackDuplicate: Bool
            if let last = lastEmittedUserPrompt,
               last.preview == prompt.preview,
               abs(prompt.timestamp.timeIntervalSince(last.timestamp)) <= 2.0
            {
                isBackToBackDuplicate = true
            } else {
                isBackToBackDuplicate = false
            }

            if !isBackToBackDuplicate {
                lastEmittedUserPrompt = (prompt.preview, prompt.timestamp)
                events.append(.userPrompt(prompt))
            }
        }

        switch type {
        case "event_msg":
            guard let payloadType = AdapterJSON.string(payload["type"]) else { return events }
            switch payloadType {
            case "task_started":
                events.append(.sessionStatus(.running))

            case "task_complete", "turn_aborted":
                events.append(.sessionStatus(.idle))

            case "exec_approval_request", "apply_patch_approval_request":
                events.append(.sessionStatus(.waitingInput))

            case "collab_agent_spawn_begin", "collab_agent_spawn_end", "agent_spawned":
                let callID = AdapterJSON.string(payload["call_id"])
                let primaryID = AdapterJSON.firstString(
                    in: payload,
                    keys: ["new_thread_id", "agent_id", "receiver_thread_id", "call_id"]
                )
                if let primaryID {
                    let aliases = (callID != nil && callID != primaryID) ? [callID!] : []
                    let name = AdapterJSON.firstString(
                        in: payload,
                        keys: ["new_agent_nickname", "new_agent_role", "agent_role", "agent_type"]
                    ) ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.firstString(in: payload, keys: ["prompt", "message"])
                    )
                    let isProvisional = (primaryID == callID && AdapterJSON.string(payload["new_thread_id"]) == nil && AdapterJSON.string(payload["agent_id"]) == nil)
                    events.append(.subagentUpsert(.started(
                        id: primaryID,
                        aliasIDs: aliases,
                        name: name,
                        task: task,
                        isProvisional: isProvisional,
                        timestamp: timestamp
                    )))
                }

            case "collab_close_end", "collab_agent_closed":
                if let targetID = AdapterJSON.firstString(
                    in: payload,
                    keys: ["receiver_thread_id", "agent_id", "call_id"]
                ) {
                    events.append(.subagentUpsert(.finished(
                        id: targetID,
                        timestamp: timestamp
                    )))
                }

            case "collab_waiting_end":
                if let statuses = payload["statuses"] as? [String: Any] {
                    for agentID in statuses.keys.sorted() {
                        guard let rawState = statuses[agentID],
                              let statusStr = Self.extractCollabStatusString(from: rawState)
                        else { continue }

                        let isError = statusStr.contains("error")
                            || statusStr.contains("fail")
                            || statusStr.contains("abort")
                            || statusStr.contains("timeout")
                            || statusStr.contains("timed_out")
                        let isCompleted = isError
                            || statusStr.contains("complete")
                            || statusStr.contains("done")
                            || statusStr.contains("shutdown")
                            || statusStr.contains("closed")
                            || statusStr.contains("cancel")

                        if isCompleted {
                            events.append(.subagentUpsert(.finished(
                                id: agentID,
                                isError: isError,
                                timestamp: timestamp
                            )))
                        } else {
                            events.append(.subagentUpsert(.activity(
                                id: agentID,
                                timestamp: timestamp
                            )))
                        }
                    }
                }

            default:
                break
            }

        case "response_item":
            guard let payloadType = AdapterJSON.string(payload["type"]) else { return events }
            switch payloadType {
            case "function_call":
                let name = AdapterJSON.string(payload["name"])?.lowercased() ?? ""
                let callID = AdapterJSON.string(payload["call_id"]) ?? nextSequenceID(prefix: "codex-sub")
                let args = AdapterJSON.parseEmbeddedJSON(payload["arguments"]) as? [String: Any] ?? [:]

                if CodexLogAdapter.spawnToolNames.contains(name) {
                    let role = AdapterJSON.firstString(in: args, keys: ["agent_type", "role", "nickname"])
                        ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.firstString(in: args, keys: ["message", "task", "prompt", "description"])
                    )
                    trackedCalls[callID] = TrackedCall(
                        id: callID,
                        name: role,
                        task: task,
                        isAsync: name == "spawn_agent"
                    )
                    events.append(.subagentUpsert(.started(
                        id: callID,
                        name: role,
                        task: task,
                        isProvisional: true,
                        timestamp: timestamp
                    )))
                } else if name == "close_agent" {
                    if let targetID = AdapterJSON.firstString(in: args, keys: ["id", "agent_id"]) {
                        events.append(.subagentUpsert(.finished(id: targetID, timestamp: timestamp)))
                    }
                } else if name == "send_input" {
                    if let targetID = AdapterJSON.firstString(in: args, keys: ["id", "agent_id"]) {
                        let msg = AdapterJSON.compactSummary(AdapterJSON.string(args["message"]), maxLength: 60)
                        events.append(.subagentUpsert(.activity(
                            id: targetID,
                            activity: msg,
                            timestamp: timestamp
                        )))
                    }
                }

            case "function_call_output":
                guard let callID = AdapterJSON.string(payload["call_id"]),
                      let tracked = trackedCalls[callID]
                else { return events }

                let rawOutput = payload["output"]
                let outDict = AdapterJSON.parseEmbeddedJSON(rawOutput) as? [String: Any]
                let outputIsError = Self.outputIndicatesError(payload: payload, outDict: outDict, rawOutput: rawOutput)

                if let outDict,
                   let spawnedID = AdapterJSON.firstString(in: outDict, keys: ["agent_id", "thread_id", "id"])
                {
                    let aliases = spawnedID == callID ? [] : [callID]
                    let nickname = AdapterJSON.string(outDict["nickname"]) ?? tracked.name
                    trackedCalls.removeValue(forKey: callID)
                    if tracked.isAsync && !outputIsError {
                        events.append(.subagentUpsert(.started(
                            id: spawnedID,
                            aliasIDs: aliases,
                            name: nickname,
                            task: tracked.task,
                            isProvisional: false,
                            timestamp: timestamp
                        )))
                    } else {
                        events.append(.subagentUpsert(.finished(
                            id: spawnedID,
                            aliasIDs: aliases,
                            name: nickname,
                            task: tracked.task,
                            isError: outputIsError,
                            timestamp: timestamp
                        )))
                    }
                } else if !tracked.isAsync || outputIsError {
                    // Either a synchronous call completed, or an async `spawn_agent` failed without
                    // returning an agent/thread ID — never leave a failed spawn stuck `.running`.
                    trackedCalls.removeValue(forKey: callID)
                    events.append(.subagentUpsert(.finished(
                        id: callID,
                        name: tracked.name,
                        task: tracked.task,
                        isError: outputIsError,
                        timestamp: timestamp
                    )))
                }

            default:
                break
            }

        default:
            break
        }

        return events
    }

    private func nextSequenceID(prefix: String) -> String {
        sequence += 1
        return "\(prefix)-\(sequence)"
    }

    /// Deterministic status extraction for `collab_waiting_end`: prefers explicit `"status"` /
    /// `"state"` / `"type"` / `"kind"` keys, falling back to single-key externally-tagged enum
    /// objects (never reading a random key from a multi-key dictionary).
    private static func extractCollabStatusString(from rawState: Any) -> String? {
        if let str = AdapterJSON.string(rawState) {
            return str.lowercased()
        }
        if let dict = rawState as? [String: Any] {
            if let explicit = AdapterJSON.firstString(in: dict, keys: ["status", "state", "type", "kind"]) {
                return explicit.lowercased()
            }
            if dict.count == 1, let onlyKey = dict.keys.first {
                return onlyKey.lowercased()
            }
        }
        return nil
    }

    private static func outputIndicatesError(
        payload: [String: Any],
        outDict: [String: Any]?,
        rawOutput: Any?
    ) -> Bool {
        if AdapterJSON.bool(payload["is_error"]) == true {
            return true
        }
        if let outDict {
            if AdapterJSON.bool(outDict["is_error"]) == true || AdapterJSON.bool(outDict["error"]) == true {
                return true
            }
            if AdapterJSON.string(outDict["error"]) != nil {
                return true
            }
            if let status = AdapterJSON.firstString(in: outDict, keys: ["status", "state"])?.lowercased(),
               status == "error" || status == "failed" || status == "aborted"
            {
                return true
            }
            return false
        }
        if let text = AdapterJSON.string(rawOutput)?.lowercased() {
            return text.hasPrefix("error")
                || text.hasPrefix("failed")
                || text.contains("failed to spawn")
                || text.contains("cannot spawn")
        }
        return false
    }
}

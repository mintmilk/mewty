import Darwin
import Foundation
import OSLog

/// Log adapter for Claude Code transcripts:
/// - Main session: `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`
///   Tracks `Agent` / `Task` tool invocations, synchronous `tool_result` completion,
///   background `async_launched` launches (`toolUseResult.agentId`), `<task-notification>`
///   completion envelopes, `agent_progress` updates, and single-pass user prompt extraction.
/// - Subagents dir: `~/.claude/projects/<encoded-cwd>/<session-id>/subagents/`
///   Tracks `agent-<id>.jsonl` live tool execution / `AskUserQuestion` / `end_turn`
///   and `agent-<id>.meta.json` (`agentType`, `description`, `toolUseId`, `finished`).
public struct ClaudeLogAdapter: SubagentDirectoryAdapter {
    public static let subagentFilePrefix = "agent-"
    public static let transcriptExtension = ".jsonl"
    public static let metadataExtension = ".meta.json"
    private static let maxMetadataFileBytes = 64 * 1024
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "ClaudeLogAdapter")

    public let agentKind: AgentKind = .claude

    private let processes: ClaudeProcessRecords.ProcessTable

    public init() {
        self.init(processes: .live)
    }

    init(processes: ClaudeProcessRecords.ProcessTable) {
        self.processes = processes
    }

    public func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser {
        ClaudeSessionParser(mainTranscriptPath: mainTranscriptPath)
    }

    public func subagentsDirectory(forMainTranscriptPath mainPath: String) -> String? {
        Self.subagentsDirectoryPath(forMainTranscriptPath: mainPath)
    }

    public func isRelevantSubagentFile(_ fileName: String) -> Bool {
        guard fileName.hasPrefix(Self.subagentFilePrefix) else { return false }
        return fileName.hasSuffix(Self.transcriptExtension) || fileName.hasSuffix(Self.metadataExtension)
    }

    public func isSubagentMetadataFile(_ fileName: String) -> Bool {
        fileName.hasPrefix(Self.subagentFilePrefix) && fileName.hasSuffix(Self.metadataExtension)
    }

    public func subagentID(forSubagentFileName fileName: String) -> String? {
        guard fileName.hasPrefix(Self.subagentFilePrefix) else { return nil }
        if fileName.hasSuffix(Self.transcriptExtension) {
            let trimmed = String(
                fileName
                    .dropFirst(Self.subagentFilePrefix.count)
                    .dropLast(Self.transcriptExtension.count)
            )
            return trimmed.isEmpty ? nil : trimmed
        }
        if fileName.hasSuffix(Self.metadataExtension) {
            let trimmed = String(
                fileName
                    .dropFirst(Self.subagentFilePrefix.count)
                    .dropLast(Self.metadataExtension.count)
            )
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        if !line.contains("\"assistant\"") && !line.contains("\"user\"") {
            return []
        }
        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"])
        else { return [] }

        let resolvedID = AdapterJSON.string(obj["agentId"]) ?? subagentID
        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()

        switch type {
        case "assistant":
            guard let message = obj["message"] as? [String: Any] else { return [] }
            let stopReason = AdapterJSON.string(message["stop_reason"])

            if let blocks = message["content"] as? [[String: Any]] {
                let summary = Self.inspectAssistantToolUses(in: blocks)
                if summary.asksUser {
                    return [.subagentUpsert(.waitingInput(
                        id: resolvedID,
                        activity: "Waiting for input",
                        transcriptPath: transcriptPath,
                        timestamp: timestamp
                    ))]
                }
                if let latestActivity = summary.latestToolActivity {
                    return [.subagentUpsert(.activity(
                        id: resolvedID,
                        activity: latestActivity,
                        transcriptPath: transcriptPath,
                        timestamp: timestamp
                    ))]
                }
            }

            if let stopReason, Self.terminalStopReasons.contains(stopReason) {
                return [.subagentUpsert(.finished(
                    id: resolvedID,
                    isError: stopReason == "refusal" || AdapterJSON.bool(obj["isApiErrorMessage"]) == true,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }

        case "user":
            guard let content = (obj["message"] as? [String: Any])?["content"],
                  !Self.isInterruptionMarker(content)
            else { return [] }
            let isToolResult = (content as? [[String: Any]])?
                .contains { ($0["type"] as? String) == "tool_result" } == true
            if isToolResult {
                return [.subagentUpsert(.activity(
                    id: resolvedID,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }
            // Every run opens with a message to the subagent, also one that resumes it.
            return [.subagentUpsert(.started(
                id: resolvedID,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]

        default:
            break
        }

        return []
    }

    public func parseSubagentMetadataFile(at path: String, subagentID: String) -> [LogStreamEvent] {
        guard let (data, mtime) = Self.readBoundedFile(at: path, maxBytes: Self.maxMetadataFileBytes),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }

        let name = AdapterJSON.firstString(in: obj, keys: ["agentType", "name"])
        let task = AdapterJSON.compactSummary(AdapterJSON.string(obj["description"]))
        let toolUseID = AdapterJSON.firstString(in: obj, keys: ["toolUseId", "tool_use_id"])
        // Claude Code rewrites this file, without `finished`, when it resumes the subagent.
        let isFinished = AdapterJSON.bool(obj["finished"]) == true

        let jsonlPath = URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .appendingPathComponent("\(Self.subagentFilePrefix)\(subagentID)\(Self.transcriptExtension)")
            .path

        let aliases = toolUseID.map { [$0] } ?? []

        return [.subagentUpsert(SubagentUpdate(
            id: subagentID,
            aliasIDs: aliases,
            name: name,
            task: task,
            change: isFinished ? .finished(isError: false) : .unfinished,
            transcriptPath: jsonlPath,
            timestamp: mtime
        ))]
    }

    public func currentTranscript(context: TranscriptDiscoveryContext) -> CurrentTranscript {
        guard let pid = context.agentPID,
              let record = processRecords(in: context).record(ofAgent: pid)
        else { return .unknown }
        // Avoid scanning every folder under `~/.claude/projects/` on repeated `.notWrittenYet`
        // retries for a brand-new non-resumed session whose ID we already checked once.
        let skipCrossProjectScan = !context.isResuming
            && context.isExactSessionID
            && context.sessionID == record.sessionID
        if let url = transcript(of: record, in: context, allowCrossProjectScan: !skipCrossProjectScan) {
            return .at(path: url.path, sessionID: record.sessionID)
        }
        return .notWrittenYet(sessionID: record.sessionID)
    }

    /// Returns the `<config>/sessions/<pid>.json` path to watch via `kqueue` for same-PID session switches.
    func sessionRecordWatchPath(context: TranscriptDiscoveryContext) -> String? {
        guard let pid = context.agentPID else { return nil }
        let records = processRecords(in: context)
        if let existingPath = records.record(ofAgent: pid)?.filePath {
            return existingPath
        }
        return records.expectedRecordPath(forProcess: pid)
    }

    public func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL? {
        var context = context
        if let pid = context.agentPID {
            context.occupiedTranscriptPaths.formUnion(
                processRecords(in: context).recordsOfOthers(than: pid)
                    .compactMap { transcript(of: $0, in: context)?.path }
            )
        }
        let projects = Self.projectsDirectory(in: context)
        return TranscriptFileSearch.find(for: context) { workingDirectory in
            projects.appendingPathComponent(Self.projectDirectoryName(for: workingDirectory), isDirectory: true)
        }
    }

    private func processRecords(in context: TranscriptDiscoveryContext) -> ClaudeProcessRecords {
        ClaudeProcessRecords(configDirectory: context.agentDirectory, processes: processes)
    }

    private func transcript(
        of record: ClaudeProcessRecords.Record,
        in context: TranscriptDiscoveryContext,
        allowCrossProjectScan: Bool = true
    ) -> URL? {
        let fileName = record.sessionID + Self.transcriptExtension
        let projects = Self.projectsDirectory(in: context)
        let expectedDirName = Self.projectDirectoryName(for: record.workingDirectory ?? context.workingDirectory)
        let expected = projects
            .appendingPathComponent(expectedDirName)
            .appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: expected.path) {
            return expected
        }
        let fallbackDirName = Self.projectDirectoryName(for: context.workingDirectory)
        if fallbackDirName != expectedDirName {
            let fallback = projects
                .appendingPathComponent(fallbackDirName)
                .appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: fallback.path) {
                return fallback
            }
        }
        guard allowCrossProjectScan else { return nil }
        // The process may have changed its directory since the session began.
        let others = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        return others.lazy
            .filter { $0.lastPathComponent != expectedDirName && $0.lastPathComponent != fallbackDirName }
            .map { $0.appendingPathComponent(fileName) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func projectsDirectory(in context: TranscriptDiscoveryContext) -> URL {
        context.agentDirectory.appendingPathComponent("projects", isDirectory: true)
    }

    /// Claude Code replaces `/`, `_`, `.`, spaces, and anything else but letters and digits with `-`.
    static func projectDirectoryName(for workingDirectory: String) -> String {
        String(PathUtils.normalize(workingDirectory).map { character in
            character.isASCII && (character.isLetter || character.isNumber) ? character : "-"
        })
    }

    // MARK: - User Prompts

    private static let promptNoisePrefixes: [String] = [
        "<local-command-caveat>",
        "<command-name>",
        "<command-message>",
        "<command-args>",
        "<local-command-stdout>",
        "<local-command-stderr>",
        "<bash-input>",
        "<bash-stdout>",
        "<bash-stderr>",
        "<system-reminder>",
        "<task-notification>",
        "[request interrupted by user",
    ]

    /// Whether the harness wrote this in the user's name.
    private static func isPromptNoise(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.isEmpty || promptNoisePrefixes.contains { text.hasPrefix($0) }
    }

    static func prompt(in record: [String: Any]) -> PromptHistoryEntry? {
        guard record["type"] as? String == "user",
              AdapterJSON.bool(record["isSidechain"]) != true,
              AdapterJSON.bool(record["isMeta"]) != true,
              AdapterJSON.bool(record["isCompactSummary"]) != true,
              AdapterJSON.bool(record["isVisibleInTranscriptOnly"]) != true,
              let message = record["message"] as? [String: Any],
              message["role"] as? String == "user",
              let text = PromptRecord.text(in: message["content"], ignoring: isPromptNoise),
              !isPromptNoise(text)
        else { return nil }
        return PromptRecord.entry(
            .claude,
            text: text,
            ids: [record["uuid"], record["promptId"]],
            timestamp: AdapterJSON.parseTimestamp(record["timestamp"])
        )
    }

    // MARK: - Shared Internal Helpers

    fileprivate struct AgentInvocation {
        let callID: String
        let name: String
        let task: String?
        let isAsync: Bool
    }

    fileprivate struct AssistantToolSummary {
        var sawToolUse = false
        var asksUser = false
        var latestToolActivity: String?
        var agentInvocations: [AgentInvocation] = []
    }

    fileprivate static func subagentsDirectoryPath(forMainTranscriptPath mainPath: String) -> String? {
        let url = URL(fileURLWithPath: mainPath)
        guard url.pathExtension == "jsonl" else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty, !stem.hasPrefix(subagentFilePrefix) else { return nil }
        return url
            .deletingLastPathComponent()
            .appendingPathComponent(stem, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
            .path
    }

    fileprivate static let terminalStopReasons: Set<String> = [
        "end_turn", "max_tokens", "stop_sequence", "refusal",
    ]

    /// Matches `[Request interrupted by user]` and `[Request interrupted by user for tool use]`.
    fileprivate static func isInterruptionMarker(_ content: Any?) -> Bool {
        let marker = "[Request interrupted by user"
        if let text = content as? String {
            return text.hasPrefix(marker)
        }
        guard let blocks = content as? [[String: Any]] else { return false }
        return blocks.contains { ($0["text"] as? String)?.hasPrefix(marker) == true }
    }

    fileprivate static func derivedSubagentTranscriptPath(
        agentID: String?,
        mainTranscriptPath: String
    ) -> String? {
        guard let agentID, !agentID.isEmpty,
              !agentID.contains("/"), !agentID.contains(".."),
              let dir = subagentsDirectoryPath(forMainTranscriptPath: mainTranscriptPath)
        else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true)
            .appendingPathComponent("\(subagentFilePrefix)\(agentID)\(transcriptExtension)")
            .path
    }

    fileprivate static func inspectAssistantToolUses(in blocks: [[String: Any]]) -> AssistantToolSummary {
        var summary = AssistantToolSummary()

        for block in blocks where (block["type"] as? String) == "tool_use" {
            summary.sawToolUse = true
            let toolName = AdapterJSON.string(block["name"]) ?? ""
            if toolName == "AskUserQuestion" {
                summary.asksUser = true
                continue
            }
            let input = block["input"] as? [String: Any]
            if !toolName.isEmpty {
                summary.latestToolActivity = formatToolActivity(toolName: toolName, input: input)
            }
            if (toolName == "Agent" || toolName == "Task"),
               let callID = AdapterJSON.string(block["id"])
            {
                let inputDict = input ?? [:]
                let name = AdapterJSON.firstString(in: inputDict, keys: ["subagent_type", "name"])
                    ?? "Subagent"
                let task = AdapterJSON.compactSummary(
                    AdapterJSON.firstString(in: inputDict, keys: ["description", "prompt"])
                )
                let isAsync = AdapterJSON.bool(inputDict["run_in_background"]) ?? false
                summary.agentInvocations.append(
                    AgentInvocation(callID: callID, name: name, task: task, isAsync: isAsync)
                )
            }
        }
        return summary
    }

    fileprivate static func formatToolActivity(toolName: String, input: [String: Any]?) -> String {
        guard let input else { return toolName }
        switch toolName {
        case "Bash":
            if let desc = AdapterJSON.compactSummary(AdapterJSON.string(input["description"]), maxLength: 48) {
                return desc
            }
            if let cmd = AdapterJSON.compactSummary(AdapterJSON.string(input["command"]), maxLength: 40) {
                return "Bash: \(cmd)"
            }
        case "Read", "Edit", "Write":
            if let path = AdapterJSON.string(input["file_path"]) {
                return "\(toolName) \((path as NSString).lastPathComponent)"
            }
        case "Grep", "Glob":
            if let pattern = AdapterJSON.compactSummary(AdapterJSON.string(input["pattern"]), maxLength: 36) {
                return "\(toolName) \(pattern)"
            }
        default:
            break
        }
        return toolName
    }

    private static func readBoundedFile(at path: String, maxBytes: Int) -> (data: Data, mtime: Date)? {
        guard let result = POSIXFileReader.readBounded(atPath: path, maxBytes: maxBytes) else {
            return nil
        }
        if result.exceededLimit {
            logger.warning("Skipping oversized metadata file (> \(maxBytes) bytes): \(path, privacy: .public)")
            return nil
        }
        return (result.data, result.mtime)
    }
}

// MARK: - Stateful Per-Session Parser

private final class ClaudeSessionParser: AgentSessionParser, @unchecked Sendable {
    private struct TrackedCall {
        let id: String
        var name: String?
        var task: String?
        var agentID: String?
        var isAsync: Bool
    }

    let agentKind: AgentKind = .claude
    let mainTranscriptPath: String

    private var trackedCalls: [String: TrackedCall] = [:]
    /// Notices that a task ended which the agent has yet to be handed.
    private var queuedNotices: Set<String> = []

    init(mainTranscriptPath: String) {
        self.mainTranscriptPath = mainTranscriptPath
    }

    func parseMainTranscriptLine(_ line: String) -> [LogStreamEvent] {
        // Fast pre-filter for high-throughput >10MB JSONL scanning:
        // skip bulky api-request/file-history/snapshot lines without full JSON parsing.
        if !line.contains("\"assistant\"")
            && !line.contains("\"user\"")
            && !line.contains("\"queue-operation\"")
            && !line.contains("\"progress\"")
            && !line.contains("\"api_error\"")
            && !line.contains("\"stop_hook_summary\"")
            && !line.contains("\"compact_boundary\"")
            && !line.contains("\"custom-title\"")
            && !line.contains("\"ai-title\"")
            && !line.contains("\"summary\"")
        {
            return []
        }

        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        switch type {
        case "assistant":
            guard AdapterJSON.bool(obj["isSidechain"]) != true else { return [] }
            guard let message = obj["message"] as? [String: Any] else { return [] }

            var summary = ClaudeLogAdapter.AssistantToolSummary()
            if let blocks = message["content"] as? [[String: Any]] {
                summary = ClaudeLogAdapter.inspectAssistantToolUses(in: blocks)
                for invocation in summary.agentInvocations {
                    trackedCalls[invocation.callID] = TrackedCall(
                        id: invocation.callID,
                        name: invocation.name,
                        task: invocation.task,
                        agentID: nil,
                        isAsync: invocation.isAsync
                    )
                    events.append(.subagentUpsert(.started(
                        id: invocation.callID,
                        name: invocation.name,
                        task: invocation.task,
                        timestamp: timestamp
                    )))
                }
            }

            let stopReason = AdapterJSON.string(message["stop_reason"])
            if summary.asksUser {
                events.append(.sessionStatus(.waitingInput))
            } else if summary.sawToolUse || stopReason == "tool_use" {
                events.append(.sessionStatus(.running))
            } else if let stopReason, ClaudeLogAdapter.terminalStopReasons.contains(stopReason) {
                // With `tool_use`, Claude carries on after the error by itself.
                let isError = stopReason == "refusal" || AdapterJSON.bool(obj["isApiErrorMessage"]) == true
                events.append(isError ? .sessionStoppedOnError : .sessionStatus(.idle))
            }

        case "user":
            guard AdapterJSON.bool(obj["isSidechain"]) != true else { return [] }

            let extractedPrompt = ClaudeLogAdapter.prompt(in: obj)
            if let prompt = extractedPrompt {
                events.append(.userPrompt(prompt))
            }

            let message = obj["message"] as? [String: Any]
            let content = message?["content"]

            // 1. Background subagent `<task-notification>` delivered as user message. One that was
            // queued has been dealt with, and the subagent may have been resumed in the meantime.
            if let text = content as? String, text.contains("<task-notification>") {
                let alreadyQueued = queuedNotices.filter { text.contains($0) }
                queuedNotices.subtract(alreadyQueued)
                if alreadyQueued.isEmpty, let update = parseTaskNotification(text, timestamp: timestamp) {
                    events.append(.subagentUpsert(update))
                }
                return events
            }

            // 2. `tool_result` blocks matching previously spawned `Agent` / `Task` calls.
            var sawAnyToolResult = false
            if let blocks = content as? [[String: Any]] {
                let toolResultBlocks = blocks.filter { ($0["type"] as? String) == "tool_result" }
                sawAnyToolResult = !toolResultBlocks.isEmpty

                let topResult = obj["toolUseResult"] as? [String: Any]
                let topResultToolUseID = topResult.flatMap {
                    AdapterJSON.firstString(in: $0, keys: ["toolUseId", "tool_use_id"])
                }
                let isSingleToolResult = (toolResultBlocks.count == 1)

                for block in toolResultBlocks {
                    guard let callID = AdapterJSON.string(block["tool_use_id"]) else { continue }
                    let tracked = trackedCalls[callID]

                    // Prevent multi-tool_result cross-aliasing: only bind top-level `toolUseResult`
                    // when its explicit toolUseId matches `callID`, OR when there is strictly one
                    // `tool_result` block in this message.
                    let topMatchesBlock: Bool
                    if let explicitID = topResultToolUseID {
                        topMatchesBlock = (explicitID == callID)
                    } else {
                        topMatchesBlock = isSingleToolResult
                    }
                    let applicableTopResult = topMatchesBlock ? topResult : nil

                    let resultAgentID = applicableTopResult.flatMap { AdapterJSON.string($0["agentId"]) }
                    let resultStatus = applicableTopResult.flatMap { AdapterJSON.string($0["status"]) }?.lowercased()
                    let isAsyncLaunch = (applicableTopResult.flatMap { AdapterJSON.bool($0["isAsync"]) } ?? false)
                        || resultStatus == "async_launched"

                    guard tracked != nil || resultAgentID != nil else { continue }

                    let canonicalID = resultAgentID ?? tracked?.agentID ?? callID
                    let aliases = canonicalID == callID ? [] : [callID]
                    let derivedTranscript = ClaudeLogAdapter.derivedSubagentTranscriptPath(
                        agentID: resultAgentID,
                        mainTranscriptPath: mainTranscriptPath
                    )
                    let description = applicableTopResult.flatMap {
                        AdapterJSON.compactSummary(AdapterJSON.string($0["description"]))
                    } ?? tracked?.task

                    if var updatedCall = tracked {
                        updatedCall.agentID = canonicalID
                        updatedCall.isAsync = updatedCall.isAsync || isAsyncLaunch
                        trackedCalls[callID] = updatedCall
                    }

                    if isAsyncLaunch {
                        events.append(.subagentUpsert(.started(
                            id: canonicalID,
                            aliasIDs: aliases,
                            name: tracked?.name,
                            task: description,
                            transcriptPath: derivedTranscript,
                            timestamp: timestamp
                        )))
                    } else {
                        let isError = (AdapterJSON.bool(block["is_error"]) ?? false)
                            || resultStatus == "error"
                            || resultStatus == "failed"
                        trackedCalls.removeValue(forKey: callID)
                        events.append(.subagentUpsert(.finished(
                            id: canonicalID,
                            aliasIDs: aliases,
                            name: tracked?.name,
                            task: description,
                            isError: isError,
                            transcriptPath: derivedTranscript,
                            timestamp: timestamp
                        )))
                    }
                }
            }

            // Rejecting a tool logs its result first and this marker right after, with no further
            // assistant message to end the turn. This is an interruption, never a completed turn.
            if ClaudeLogAdapter.isInterruptionMarker(content) {
                events.append(.sessionTurnCancelled)
            } else if sawAnyToolResult || extractedPrompt != nil {
                events.append(.sessionStatus(.running))
            }

        case "queue-operation":
            guard let content = AdapterJSON.string(obj["content"]),
                  content.contains("<task-notification>")
            else { break }
            // Queued the moment the task ends. Other operations repeat the notice when it leaves the
            // queue, however much later that is.
            if AdapterJSON.string(obj["operation"]) == "enqueue" {
                queuedNotices.insert(content)
                if let update = parseTaskNotification(content, timestamp: timestamp) {
                    events.append(.subagentUpsert(update))
                }
            } else {
                queuedNotices.remove(content)
            }

        case "progress":
            if let data = obj["data"] as? [String: Any],
               AdapterJSON.string(data["type"]) == "agent_progress"
            {
                let agentID = AdapterJSON.string(data["agentId"])
                let parentToolUseID = AdapterJSON.string(obj["parentToolUseID"])
                    ?? AdapterJSON.string(data["parentToolUseID"])
                guard let primaryID = agentID ?? parentToolUseID else { return [] }
                let aliases = (agentID != nil && parentToolUseID != nil && agentID != parentToolUseID)
                    ? [parentToolUseID!]
                    : []
                let progressSummary = extractProgressSummary(from: data)
                let derivedTranscript = ClaudeLogAdapter.derivedSubagentTranscriptPath(
                    agentID: agentID,
                    mainTranscriptPath: mainTranscriptPath
                )
                if progressSummary?.asksUser == true {
                    events.append(.subagentUpsert(.waitingInput(
                        id: primaryID,
                        aliasIDs: aliases,
                        activity: "Waiting for input",
                        transcriptPath: derivedTranscript,
                        timestamp: timestamp
                    )))
                } else {
                    events.append(.subagentUpsert(.activity(
                        id: primaryID,
                        aliasIDs: aliases,
                        activity: progressSummary?.latestToolActivity,
                        transcriptPath: derivedTranscript,
                        timestamp: timestamp
                    )))
                }
            }

        case "system":
            guard AdapterJSON.bool(obj["isSidechain"]) != true else { return [] }
            switch AdapterJSON.string(obj["subtype"]) {
            case "api_error":
                events.append(.sessionRequestFailed)
            case "stop_hook_summary":
                let hasErrors = (obj["hookErrors"] as? [Any])?.isEmpty == false
                let prevented = AdapterJSON.bool(obj["preventedContinuation"]) == true
                if hasErrors && !prevented {
                    events.append(.sessionStatus(.running))
                }
            case "compact_boundary":
                if let meta = obj["compactMetadata"] as? [String: Any],
                   AdapterJSON.string(meta["trigger"])?.lowercased() == "manual"
                {
                    events.append(.sessionStatus(.idle))
                }
            default:
                break
            }

        case "custom-title":
            if let title = AdapterJSON.compactSummary(
                AdapterJSON.firstString(in: obj, keys: ["customTitle", "custom_title", "title"]),
                maxLength: 120
            ) {
                events.append(.sessionTitle(title))
            }

        case "ai-title":
            if let title = AdapterJSON.compactSummary(
                AdapterJSON.firstString(in: obj, keys: ["aiTitle", "ai_title", "title"]),
                maxLength: 120
            ) {
                events.append(.sessionTitle(title))
            }

        case "summary":
            if let title = AdapterJSON.compactSummary(
                AdapterJSON.string(obj["summary"]),
                maxLength: 120
            ) {
                events.append(.sessionTitle(title))
            }

        default:
            break
        }

        return events
    }

    private func parseTaskNotification(_ text: String, timestamp: Date) -> SubagentUpdate? {
        let taskID = AdapterJSON.extractXMLTag("task-id", from: text)
        let toolUseID = AdapterJSON.extractXMLTag("tool-use-id", from: text)
        guard let primaryID = taskID ?? toolUseID else { return nil }

        let rawStatus = AdapterJSON.extractXMLTag("status", from: text)?.lowercased() ?? "completed"
        let isRunning = (rawStatus == "running" || rawStatus == "in_progress")
        let isError = (rawStatus == "failed" || rawStatus == "error")
        let summary = AdapterJSON.compactSummary(AdapterJSON.extractXMLTag("summary", from: text))

        let aliases = (taskID != nil && toolUseID != nil && taskID != toolUseID) ? [toolUseID!] : []
        let tracked = toolUseID.flatMap { trackedCalls[$0] }
        let transcriptPath = ClaudeLogAdapter.derivedSubagentTranscriptPath(
            agentID: taskID,
            mainTranscriptPath: mainTranscriptPath
        )
        // Background commands end with the same kind of notice, but only subagents keep a log.
        guard tracked != nil || transcriptPath.map(FileManager.default.fileExists(atPath:)) == true else {
            return nil
        }
        if !isRunning, let toolUseID {
            trackedCalls.removeValue(forKey: toolUseID)
        }

        if isRunning {
            return .started(
                id: primaryID,
                aliasIDs: aliases,
                name: tracked?.name,
                task: tracked?.task ?? summary,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            )
        }
        return .finished(
            id: primaryID,
            aliasIDs: aliases,
            name: tracked?.name,
            task: tracked?.task ?? summary,
            isError: isError,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        )
    }

    private func extractProgressSummary(from data: [String: Any]) -> ClaudeLogAdapter.AssistantToolSummary? {
        guard let msg = data["message"] as? [String: Any],
              let inner = msg["message"] as? [String: Any],
              let blocks = inner["content"] as? [[String: Any]]
        else { return nil }

        return ClaudeLogAdapter.inspectAssistantToolUses(in: blocks)
    }
}

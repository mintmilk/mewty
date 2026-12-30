import AppKit
import Darwin
import Foundation
import SQLite3
import Testing
@testable import MewtyCore

private func openFDPaths(prefix: String) -> [String] {
    var result: [String] = []
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    for fd: Int32 in 3 ..< 4096 {
        if Darwin.fcntl(fd, F_GETPATH, &buffer) == 0 {
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let path = String(decoding: bytes, as: UTF8.self)
            if path.hasPrefix(prefix) || path.hasPrefix("/private" + prefix) {
                result.append(path)
            }
        }
    }
    return result
}

/// Files are closed in the background, so allow a moment before calling one leaked.
private func expectAllFilesClosed(under prefix: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0 ..< 200 where !openFDPaths(prefix: prefix).isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(openFDPaths(prefix: prefix).isEmpty, sourceLocation: sourceLocation)
}

@Suite("Subagent Adapters, Tracker & Collapsible Tree UI")
struct SubagentTrackerAndUITests {
    // MARK: - 1. Per-Agent Adapter Tests

    @Test("An Inbox row keeps up when what its subagents want changes but their number does not")
    @MainActor
    func inboxRowFollowsSubagentStates() {
        let id = UUID()
        let start = Date()
        func show(_ states: [SubagentState], completed: Bool = true, in row: TabRowView) {
            row.configure(
                snapshot: TabSnapshot(
                    id: id, displayTitle: "repo · claude", projectName: "repo", workingDirectory: "/repo",
                    agentKind: .claude, status: .idle, hasCompletedTurn: completed,
                    subagents: states.enumerated().map { index, state in
                        SubagentNode(id: "\(index)", name: "sub", state: state, startedAt: start, updatedAt: start)
                    },
                    isSubagentTreeExpanded: true, isActive: false
                ),
                index: 1, isInboxMode: true, displayPreferences: .default
            )
        }
        func makeRow() -> TabRowView {
            TabRowView(tabID: id, theme: ThemeManager.fallbackOneDark, onRailAction: { _ in })
        }

        let row = makeRow()
        show([.failed(seen: false), .running], in: row)
        #expect(row.subtitleTextField.stringValue == "sub failed")
        show([.failed(seen: false), .waitingInput], in: row)
        #expect(row.subtitleTextField.stringValue == "sub waiting for input")

        let (reused, fresh) = (makeRow(), makeRow())
        show([], completed: false, in: reused)
        show([], in: reused)
        show([], in: fresh)
        #expect(reused.subtitleTextField.textColor == fresh.subtitleTextField.textColor)
    }

    @Test("ClaudeLogAdapter tracks sync Agent tool, async_launched background subagent, meta.json, child JSONL, and task-notification")
    func claudeAdapterFullLifecycle() throws {
        let adapter = ClaudeLogAdapter()
        let mainPath = "/tmp/claude-proj/sess-1.jsonl"
        let parser = adapter.makeSessionParser(mainTranscriptPath: mainPath)

        #expect(adapter.subagentsDirectory(forMainTranscriptPath: mainPath) == "/tmp/claude-proj/sess-1/subagents")
        #expect(adapter.subagentID(forSubagentFileName: "agent-adad2916.jsonl") == "adad2916")
        #expect(adapter.subagentID(forSubagentFileName: "agent-adad2916.meta.json") == "adad2916")
        #expect(adapter.isSubagentMetadataFile("agent-adad2916.meta.json") == true)
        #expect(adapter.isSubagentMetadataFile("agent-adad2916.jsonl") == false)

        // 1. Spawn background Agent tool_use
        let spawnLine = #"{"type":"assistant","timestamp":"2026-12-28T13:00:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_01bg","name":"Agent","input":{"subagent_type":"Explore","description":"Analyze libghostty API","run_in_background":true}}]}}"#
        let spawnEvents = parser.parseMainTranscriptLine(spawnLine)
        let spawnUpsert = spawnEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(spawnUpsert?.id == "toolu_01bg")
        #expect(spawnUpsert?.name == "Explore")
        #expect(spawnUpsert?.task == "Analyze libghostty API")
        #expect(spawnUpsert?.change == .started)

        // 2. Async launch tool_result binds real agentId & keeps running!
        let asyncResultLine = #"{"type":"user","timestamp":"2026-12-28T13:00:01Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01bg","content":"launched"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"adad2916","description":"Analyze libghostty API"}}"#
        let asyncEvents = parser.parseMainTranscriptLine(asyncResultLine)
        let asyncUpsert = asyncEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(asyncUpsert?.id == "adad2916")
        #expect(asyncUpsert?.aliasIDs == ["toolu_01bg"])
        #expect(asyncUpsert?.change == .started)
        #expect(asyncUpsert?.transcriptPath == "/tmp/claude-proj/sess-1/subagents/agent-adad2916.jsonl")

        // 3. Child JSONL tool activity & AskUserQuestion -> waitingInput
        let childReadLine = #"{"type":"assistant","agentId":"adad2916","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/repo/Sources/GhosttyRuntime.swift"}}]}}"#
        let childRead = adapter.parseSubagentTranscriptLine(childReadLine, subagentID: "adad2916", transcriptPath: "/tmp/sub.jsonl")
        let childReadUpdate = childRead.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(childReadUpdate?.change == .progressed)
        #expect(childReadUpdate?.activity == "Read GhosttyRuntime.swift")

        let childAskLine = #"{"type":"assistant","agentId":"adad2916","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t2","name":"AskUserQuestion","input":{}}]}}"#
        let childAsk = adapter.parseSubagentTranscriptLine(childAskLine, subagentID: "adad2916", transcriptPath: "/tmp/sub.jsonl")
        let childAskUpdate = childAsk.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(childAskUpdate?.change == .waitingInput)

        // 4. `<task-notification>` queue-operation finishes background subagent
        let notifLine = #"{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>adad2916</task-id>\n<tool-use-id>toolu_01bg</tool-use-id>\n<status>completed</status>\n<summary>Found all APIs</summary>\n</task-notification>"}"#
        let notifEvents = parser.parseMainTranscriptLine(notifLine)
        let notifUpdate = notifEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(notifUpdate?.id == "adad2916")
        #expect(notifUpdate?.aliasIDs == ["toolu_01bg"])
        #expect(notifUpdate?.change == .finished(isError: false))

        // 5. Synchronous Task tool completes on tool_result with error flag
        let syncSpawn = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_sync","name":"Task","input":{"subagent_type":"Plan","description":"Draft migration plan"}}]}}"#
        _ = parser.parseMainTranscriptLine(syncSpawn)
        let syncDone = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_sync","is_error":true,"content":"failed"}]}}"#
        let syncEvents = parser.parseMainTranscriptLine(syncDone)
        let syncUpdate = syncEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(syncUpdate?.id == "toolu_sync")
        #expect(syncUpdate?.change == .finished(isError: true))
    }

    @Test("AgyLogAdapter parses real invoke_subagent, conversationId binding, swarm, and manage_subagents kill")
    func agyAdapterLifecycle() throws {
        let adapter = AgyLogAdapter()
        let mainPath = "/Users/dev/.gemini/antigravity-cli/brain/parent-1/.system_generated/logs/transcript.jsonl"
        let parser = adapter.makeSessionParser(mainTranscriptPath: mainPath)

        // 1. PLANNER_RESPONSE invoke_subagent (double-quoted JSON string args matching real agy logs)
        let invokeLine = #"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Codebase Researcher\"","TypeName":"\"research\"","Prompt":"\"Audit GhosttyRuntime.swift\""}}]}"#
        let invokeEvents = parser.parseMainTranscriptLine(invokeLine)
        let pending = invokeEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(pending?.name == "Codebase Researcher")
        #expect(pending?.task == "Audit GhosttyRuntime.swift")
        #expect(pending?.change == .started)

        // 2. GENERIC "Created the following subagent:" binds real conversationId & sibling transcript path
        let createdLine = #"{"type":"GENERIC","status":"DONE","content":"Created At: 2026-12-28\nCreated the following subagent:\n{\n  \"conversationId\": \"sub-conv-99\",\n  \"role\": \"Codebase Researcher\",\n  \"type\": \"research\"\n}"}"#
        let createdEvents = parser.parseMainTranscriptLine(createdLine)
        let bound = createdEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(bound?.id == "sub-conv-99")
        #expect(bound?.aliasIDs == [pending!.id])
        #expect(bound?.transcriptPath == "/Users/dev/.gemini/antigravity-cli/brain/sub-conv-99/.system_generated/logs/transcript.jsonl")

        // 3. Child transcript ask_question -> waitingInput
        let childAsk = #"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"ask_question","args":{}}]}"#
        let askEvents = adapter.parseSubagentTranscriptLine(childAsk, subagentID: "sub-conv-99", transcriptPath: "/tmp/t.jsonl")
        let askUpdate = askEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(askUpdate?.change == .waitingInput)

        // 4. Swarm sharded workers + kill
        let swarmLine = #"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"swarm","args":{"action":"\"add\"","name":"\"audit\"","brief":"\"Review files\"","tasks":"[\"UI\",\"Hooks\"]"}}]}"#
        let swarmEvents = parser.parseMainTranscriptLine(swarmLine)
        let swarmIDs = swarmEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u.id }; return nil }
        #expect(swarmIDs == ["audit-1", "audit-2"])

        // 5. manage_subagents kill_all
        let killAllLine = #"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill_all\""}}]}"#
        let killAllEvents = parser.parseMainTranscriptLine(killAllLine)
        #expect(killAllEvents.contains { if case .subagentMarkAllFinished = $0 { return true }; return false })
    }

    @Test("PiLogAdapter parses subagents and their statuses")
    func piAdapter() {
        let pi = PiLogAdapter()
        let piParser = pi.makeSessionParser(mainTranscriptPath: "")
        let piCall = #"{"type":"message","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"toolCall","id":"pi_1","name":"subagent","arguments":{"agent":"reviewer","task":"Check Phase 3 diff"}}]}}"#
        let piCallEvents = piParser.parseMainTranscriptLine(piCall)
        let piSub = piCallEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(piSub?.id == "pi_1")
        #expect(piSub?.name == "reviewer")
        #expect(piSub?.task == "Check Phase 3 diff")
        #expect(piSub?.change == .started)

        let piResult = #"{"type":"message","message":{"role":"toolResult","toolCallId":"pi_1","isError":false,"content":[{"type":"text","text":"ok"}]}}"#
        let piResEvents = piParser.parseMainTranscriptLine(piResult)
        let piDone = piResEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(piDone?.id == "pi_1")
        #expect(piDone?.change == .finished(isError: false))
    }

    // MARK: - 2. SubagentTracker Integration Tests (kqueue JSONL + Auto-Collapse + FD Hygiene)

    @Test("SubagentTracker fuses main JSONL + dynamic subagent directory without duplicates, auto-collapses on completion, and closes all fds")
    @MainActor
    func trackerFusesKqueueLogsWithoutDuplicates() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-tracker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainJSONL = tempDir.appendingPathComponent("sess-live.jsonl")
        let subDir = tempDir
            .appendingPathComponent("sess-live", isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
        try #"{"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":"Investigate Phase 3"}}"#
            .appending("\n")
            .write(to: mainJSONL, atomically: true, encoding: .utf8)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        var discoveredPrompts: [PromptHistoryEntry] = []
        follower.onPrompts = { discoveredPrompts.append(contentsOf: $0) }
        follower.follow(transcriptPath: mainJSONL.path, agentKind: .claude)

        for _ in 0 ..< 50 {
            if !discoveredPrompts.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(discoveredPrompts.map(\.text) == ["Investigate Phase 3"])

        // 1. Main JSONL appends Agent tool_use (`toolu_77`)
        let fh = try FileHandle(forWritingTo: mainJSONL)
        try fh.seekToEnd()
        fh.write(Data((#"{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_77","name":"Agent","input":{"subagent_type":"Explore","description":"Map Subagent UI","run_in_background":true}}]}}"# + "\n").utf8))
        try fh.synchronize()

        for _ in 0 ..< 60 {
            if tracker.nodes.count == 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(tracker.nodes.count == 1)
        #expect(tracker.nodes[0].id == "toolu_77")
        #expect(tracker.nodes[0].name == "Explore")
        #expect(tracker.nodes[0].state == .running)
        #expect(tracker.isExpanded == true)

        // 2. Dynamic `subagents/` directory created with `agent-a99.meta.json` (`toolUseId: "toolu_77"`)
        //    and `agent-a99.jsonl` -> must coalesce into ONE node `a99` (zero duplicates!) and watch child JSONL.
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let metaURL = subDir.appendingPathComponent("agent-a99.meta.json")
        let childURL = subDir.appendingPathComponent("agent-a99.jsonl")
        try #"{"agentType":"Explore","description":"Map Subagent UI","toolUseId":"toolu_77","finished":false}"#
            .write(to: metaURL, atomically: true, encoding: .utf8)
        try #"{"type":"assistant","agentId":"a99","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"c1","name":"Grep","input":{"pattern":"TabRailView"}}]}}"#
            .appending("\n")
            .write(to: childURL, atomically: true, encoding: .utf8)

        for _ in 0 ..< 80 {
            if tracker.nodes.first?.id == "a99" && tracker.nodes.first?.activity == "Grep TabRailView" {
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(tracker.nodes.count == 1)
        #expect(tracker.nodes[0].id == "a99")
        #expect(tracker.nodes[0].task == "Map Subagent UI")
        #expect(tracker.nodes[0].activity == "Grep TabRailView")
        #expect(follower.followedSubagentLogPaths.contains(PathUtils.canonicalPath(childURL.path)))

        // 3. Child JSONL emits AskUserQuestion -> subagent highlights as `.waitingInput`
        let childFH = try FileHandle(forWritingTo: childURL)
        try childFH.seekToEnd()
        childFH.write(Data((#"{"type":"assistant","agentId":"a99","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"c2","name":"AskUserQuestion","input":{}}]}}"# + "\n").utf8))
        try childFH.synchronize()

        for _ in 0 ..< 60 {
            if tracker.nodes.first?.state == .waitingInput { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(tracker.nodes[0].state == .waitingInput)

        // 4. Child JSONL emits end_turn -> marks `a99` done AND auto-collapses!
        childFH.write(Data((#"{"type":"assistant","agentId":"a99","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"All mapped."}]}}"# + "\n").utf8))
        try childFH.close()
        try fh.close()

        for _ in 0 ..< 60 {
            if tracker.nodes.first?.isFinished == true { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(tracker.nodes[0].state == .done)
        #expect(tracker.isExpanded == false) // auto-collapsed!

        // 5. User manually expands (`⌘⇧E`) -> stays pinned open!
        #expect(tracker.setExpanded(true))
        #expect(tracker.isExpanded == true)

        // 6. Stop tracker -> ZERO leaked fds!
        follower.stop()
        try await expectAllFilesClosed(under: tempDir.path)
    }

    // MARK: - 3. Collapsible Tree UI, Keyboard Toggle & Terminal Non-Occlusion Tests

    @Test("TabRailView renders hierarchical subagent tree, toggles with ⌘⇧E without encroaching on terminal stage, and surfaces waiting subagents in Inbox")
    @MainActor
    func railViewCollapsibleTreeAndNonOcclusion() throws {
        let stub = StubSession(profile: .agent(.claude, workingDirectory: "/tmp/Mewty"))
        stub.sessionID = "sess-ui"
        let t0 = Date(timeIntervalSince1970: 1000)
        stub.subagents = [
            SubagentNode(id: "root-1", name: "Explore", task: "Inspect libghostty", state: .running, startedAt: t0, updatedAt: t0),
            SubagentNode(id: "child-1", name: "Grep", task: "Find C APIs", state: .waitingInput, startedAt: t0 + 1, updatedAt: t0 + 1),
            SubagentNode(id: "root-2", name: "Reviewer", task: "Check memory footprint", state: .done, startedAt: t0 + 2, updatedAt: t0 + 2),
        ]

        // Verify single-level chronological ordering under main agent (all adapters emit flat subagents).
        #expect(stub.subagents.inOrder.map(\.id) == ["root-1", "child-1", "root-2"])

        let store = TabStore { _ in stub }
        let controller = MainWindowController(tabStore: store)
        defer { controller.close() }

        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let stageWidthExpanded = controller.stageView.frame.width
        let railWidthExpanded = controller.railView.frame.width

        // Expanded tree renders all 3 subagent rows in depth-first order.
        #expect(controller.railView.visibleSubagentIDs == ["root-1", "child-1", "root-2"])
        // Attention count includes tab because child-1 is waitingInput!
        #expect(store.attentionCount == 1)

        // Toggle via `⌘⇧E` action (`MainWindowController.toggleSubagentTree`): collapses subagent rows.
        controller.toggleSubagentTree(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(stub.isSubagentTreeExpanded == false)
        #expect(controller.railView.visibleSubagentIDs.isEmpty)

        // Terminal viewport width must remain 100% untouched (zero occlusion).
        #expect(controller.stageView.frame.width == stageWidthExpanded)
        #expect(controller.railView.frame.width == railWidthExpanded)

        // Toggle again re-expands all 3 subagent rows cleanly.
        controller.toggleSubagentTree(nil)
        #expect(stub.isSubagentTreeExpanded == true)
        #expect(controller.railView.visibleSubagentIDs == ["root-1", "child-1", "root-2"])

        // Inbox mode shows only subagents needing attention (`child-1` waitingInput), leaving running/done in normal list.
        controller.railView.setInboxMode(true)
        #expect(controller.railView.visibleSubagentIDs == ["child-1"])

        // Right Details Panel renders SUBAGENTS cleanly when opened.
        controller.toggleDetailsPanel(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.detailsPanelView.isHidden == false)
    }

    @Test("TerminalSession closes all kqueue subagent fds cleanly upon terminate()")
    @MainActor
    func terminalSessionReleasesSubagentFDsOnTerminate() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-term-sub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainLog = tempDir.appendingPathComponent("sess-term.jsonl")
        try "{}\n".write(to: mainLog, atomically: true, encoding: .utf8)

        let session = TerminalSession(profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"))
        session.logFollower.follow(transcriptPath: mainLog.path, agentKind: .claude)

        for _ in 0 ..< 50 {
            if !openFDPaths(prefix: tempDir.path).isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!openFDPaths(prefix: tempDir.path).isEmpty)

        // Terminating tab releases all kqueue file & directory descriptors asynchronously without blocking MainActor.
        session.terminate()
        try await expectAllFilesClosed(under: tempDir.path)
    }

    // MARK: - 4. Out-of-Band & Transcript Session Title Extraction (Agy, Claude, Pi)

    @Test("AgyLogAdapter discovers by exact sessionID, reads WAL SQLite preview/title, and SubagentTracker updates live via kqueue with zero leaked fds")
    @MainActor
    func agySQLiteTitleDiscoveryAndLiveKqueueUpdates() async throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agy-titles-\(UUID().uuidString)", isDirectory: true)
        let agyHome = tempHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let convID = "conv-title-42"
        let logsDir = agyHome
            .appendingPathComponent("brain/\(convID)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let mainTranscript = logsDir.appendingPathComponent("transcript.jsonl")
        try "{}\n".write(to: mainTranscript, atomically: true, encoding: .utf8)

        // Make transcript older than minimumCreationDate to verify Tier 0 exact sessionID still matches.
        let oneHourAgo = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes(
            [.creationDate: oneHourAgo, .modificationDate: oneHourAgo],
            ofItemAtPath: mainTranscript.path
        )

        let adapter = AgyLogAdapter()
        let discovered = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: "/Users/dev/unrelated",
                sessionID: convID,
                agentDirectory: tempHome.appendingPathComponent(".gemini/antigravity-cli"),
                minimumModificationDate: Date(),
                minimumCreationDate: Date()
            )
        )
        #expect(discovered?.resolvingSymlinksInPath().path == mainTranscript.resolvingSymlinksInPath().path)

        // Create WAL-mode conversation_summaries.db with empty title + preview="test" (matching real Agy behavior).
        let dbURL = agyHome.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }

        let setupSQL = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT "",
            preview TEXT NOT NULL DEFAULT "",
            workspace_uris TEXT NOT NULL DEFAULT "",
            last_modified_time DATETIME NOT NULL DEFAULT "",
            parent_conversation_id TEXT NOT NULL DEFAULT "",
            non_top_level NUMERIC NOT NULL DEFAULT 0
        );
        INSERT INTO conversation_summaries (conversation_id, title, preview, workspace_uris, last_modified_time)
        VALUES ('\(convID)', '', 'test', '["file:///Users/dev/openwrt"]', '2026-12-29 03:00:00+00:00');
        """
        #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)
        #expect(adapter.readSessionTitle(forMainTranscriptPath: mainTranscript.path) == "test")

        // Attach SubagentTracker -> SessionTitleMonitor should emit initial preview "test".
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        var receivedTitles: [(title: String, origin: LogEventOrigin)] = []
        follower.onTitle = { title, origin in
            receivedTitles.append((title, origin))
        }
        follower.follow(transcriptPath: mainTranscript.path, agentKind: .agy)

        for _ in 0 ..< 80 {
            if !receivedTitles.isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(receivedTitles.first?.title == "test")
        #expect(receivedTitles.first?.origin == .initialReplay)

        // Simulate Agy summarizer writing the generated title into SQLite WAL -> kqueue wakes & updates live!
        let updateSQL = """
        UPDATE conversation_summaries
        SET title = 'Modify tab layout and fix inbox'
        WHERE conversation_id = '\(convID)';
        """
        #expect(sqlite3_exec(db, updateSQL, nil, nil, nil) == SQLITE_OK)

        for _ in 0 ..< 100 {
            if receivedTitles.last?.title == "Modify tab layout and fix inbox" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(receivedTitles.last?.title == "Modify tab layout and fix inbox")
        #expect(receivedTitles.last?.origin == .liveLog)

        // Close writer DB and verify stop() releases 100% of kqueue fds.
        sqlite3_close(db)
        db = nil
        follower.stop()
        try await expectAllFilesClosed(under: tempHome.path)
    }

    @Test("SharedTitleWatchHub shares one kqueue watcher and batches SQLite title queries across multiple Agy tabs")
    @MainActor
    func sharedTitleWatchHubBatchesAcrossMultipleAgyTabs() async throws {
        let tempHome = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let agyHome = tempHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let dbURL = agyHome.appendingPathComponent("conversation_summaries.db")
        try FileManager.default.createDirectory(at: agyHome, withIntermediateDirectories: true)

        let path1 = agyHome.appendingPathComponent("brain/conv-1/.system_generated/logs/transcript.jsonl").path
        let path2 = agyHome.appendingPathComponent("brain/conv-2/.system_generated/logs/transcript.jsonl").path

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }

        let setupSQL = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT "",
            preview TEXT NOT NULL DEFAULT ""
        );
        INSERT INTO conversation_summaries (conversation_id, title, preview)
        VALUES ('conv-1', '', 'first preview'), ('conv-2', '', 'second preview');
        """
        #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var batchCalls = 0
            private var maxBatchSize = 0
            private var titles1: [String] = []
            private var titles2: [String] = []

            func recordBatch(size: Int) {
                lock.withLock {
                    batchCalls += 1
                    maxBatchSize = max(maxBatchSize, size)
                }
            }
            func addTitle1(_ t: String) { lock.withLock { titles1.append(t) } }
            func addTitle2(_ t: String) { lock.withLock { titles2.append(t) } }
            var stats: (calls: Int, maxSize: Int, t1: [String], t2: [String]) {
                lock.withLock { (batchCalls, maxBatchSize, titles1, titles2) }
            }
        }

        let adapter = AgyLogAdapter()
        let hub = SharedTitleWatchHub(label: "dev.mewty.test.title-hub.\(UUID().uuidString)")
        let box = Box()

        let watchPaths = adapter.sessionTitleWatchPaths(forMainTranscriptPath: path1)
        let batchRead: @Sendable ([String]) -> [String: SessionTitleLookup] = { paths in
            box.recordBatch(size: paths.count)
            return adapter.readSessionTitleLookups(forMainTranscriptPaths: paths)
        }

        let monitor1 = SessionTitleMonitor(
            transcriptPath: path1,
            pathsProvider: { watchPaths },
            batchReadLookups: batchRead,
            onTitle: { title, _ in box.addTitle1(title) },
            hub: hub
        )
        let monitor2 = SessionTitleMonitor(
            transcriptPath: path2,
            pathsProvider: { watchPaths },
            batchReadLookups: batchRead,
            onTitle: { title, _ in box.addTitle2(title) },
            hub: hub
        )
        defer {
            monitor1.stop()
            monitor2.stop()
        }

        monitor1.start()
        monitor2.start()

        for _ in 0 ..< 100 where box.stats.t1.isEmpty || box.stats.t2.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(hub.activeWatchGroupCount == 1)
        #expect(box.stats.t1 == ["first preview"])
        #expect(box.stats.t2 == ["second preview"])

        let callsBeforeUpdate = box.stats.calls
        let updateSQL = """
        UPDATE conversation_summaries SET title = 'Alpha title' WHERE conversation_id = 'conv-1';
        UPDATE conversation_summaries SET title = 'Beta title' WHERE conversation_id = 'conv-2';
        """
        #expect(sqlite3_exec(db, updateSQL, nil, nil, nil) == SQLITE_OK)

        for _ in 0 ..< 120 where box.stats.t1.last != "Alpha title" || box.stats.t2.last != "Beta title" {
            try await Task.sleep(for: .milliseconds(25))
        }
        let afterUpdate = box.stats
        #expect(afterUpdate.t1.last == "Alpha title")
        #expect(afterUpdate.t2.last == "Beta title")
        // Both tabs were resolved together in a single batched SQLite lookup.
        #expect(afterUpdate.maxSize == 2)
        #expect(afterUpdate.calls == callsBeforeUpdate + 1)

        sqlite3_close(db)
        db = nil
        monitor1.stop()
        #expect(hub.activeWatchGroupCount == 1)
        monitor2.stop()
        #expect(hub.activeWatchGroupCount == 0)
        try await expectAllFilesClosed(under: tempHome.path)
    }

    @Test("Claude and Pi parsers emit .sessionTitle")
    func claudeAndPiSessionTitles() {
        // 1. Claude JSONL title records
        let claudeParser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/c.jsonl")
        #expect(
            claudeParser.parseMainTranscriptLine(#"{"type":"custom-title","customTitle":"Fix inbox badge"}"#)
                == [.sessionTitle("Fix inbox badge")]
        )
        #expect(
            claudeParser.parseMainTranscriptLine(#"{"type":"ai-title","aiTitle":"Audit subagents"}"#)
                == [.sessionTitle("Audit subagents")]
        )
        #expect(
            claudeParser.parseMainTranscriptLine(#"{"type":"summary","summary":"Two-line tab layout"}"#)
                == [.sessionTitle("Two-line tab layout")]
        )

        // 2. Pi JSONL session_info record
        let piParser = PiLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/p.jsonl")
        #expect(
            piParser.parseMainTranscriptLine(#"{"type":"session_info","name":"Refactor sidebar"}"#)
                == [.sessionTitle("Refactor sidebar")]
        )
    }

    @Test("TabRowView renders lightweight background task count badge and hides finished subagents once rail retention expires")
    @MainActor
    func backgroundTaskBadgeAndHiddenFinishedSubagents() throws {
        let stub = StubSession(profile: .agent(.agy, workingDirectory: "/tmp/Mewty"))
        stub.status = .idle
        stub.activeBackgroundTasks = [
            BackgroundTaskInfo(id: "conv/task-1", summary: "wait_job.py 6421026"),
            BackgroundTaskInfo(id: "conv/task-2", summary: "sync_stats.sh"),
        ]
        stub.subagents = [
            SubagentNode(id: "done-hidden", name: "OldWorker", state: .done, hiddenInRail: true),
        ]

        let store = TabStore { _ in stub }
        let controller = MainWindowController(tabStore: store)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        // Hidden finished subagent disappears from rail rows AND hides the disclosure pill.
        #expect(controller.railView.visibleSubagentIDs.isEmpty)
        let row = try #require(controller.railView.rowViewsByID[stub.id])
        #expect(row.subagentDisclosureView.isHidden == true)

        // Lightweight background task badge is visible with count "2" and tooltip listing descriptions,
        // and both tab row & stage header dots show static yellow (not breathing, not gray) while waiting on scripts.
        let activeTheme = ThemeManager.shared.activeTheme
        #expect(row.backgroundTaskBadgeView.isHidden == false)
        #expect(row.statusDotView.isBreathing == false)
        #expect(row.statusDotView.layer?.backgroundColor == activeTheme.dotColor(for: .waitingBackground).cgColor)
        #expect(controller.stageView.headerView.statusDotView.isBreathing == false)
        #expect(controller.stageView.headerView.statusDotView.layer?.backgroundColor == activeTheme.dotColor(for: .waitingBackground).cgColor)
        #expect(labels(in: row.backgroundTaskBadgeView).contains("2"))
        #expect(row.backgroundTaskBadgeView.toolTip?.contains("wait_job.py 6421026") == true)
        #expect(!row.titleTextField.frame.intersects(row.backgroundTaskBadgeView.frame))
        #expect(!row.backgroundTaskBadgeView.frame.intersects(row.closeButtonView.frame))

        // Once background tasks finish, the lightweight badge hides and the dot returns to neutral.
        stub.activeBackgroundTasks = []
        stub.onChange?(stub)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(row.backgroundTaskBadgeView.isHidden == true)
        #expect(row.statusDotView.isBreathing == false)
        #expect(row.statusDotView.layer?.backgroundColor == activeTheme.dotColor(for: .neutral).cgColor)
    }
}

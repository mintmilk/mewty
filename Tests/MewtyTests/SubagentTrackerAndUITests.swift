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

@Suite("Subagent Adapters, Tracker & Collapsible Tree UI")
struct SubagentTrackerAndUITests {
    // MARK: - 1. Per-Agent Adapter Tests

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
        #expect(spawnUpsert?.status == .running)
        #expect(spawnUpsert?.isFinished == false)

        // 2. Async launch tool_result binds real agentId & keeps running!
        let asyncResultLine = #"{"type":"user","timestamp":"2026-12-28T13:00:01Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01bg","content":"launched"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"adad2916","description":"Analyze libghostty API"}}"#
        let asyncEvents = parser.parseMainTranscriptLine(asyncResultLine)
        let asyncUpsert = asyncEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(asyncUpsert?.id == "adad2916")
        #expect(asyncUpsert?.aliasIDs == ["toolu_01bg"])
        #expect(asyncUpsert?.status == .running)
        #expect(asyncUpsert?.isFinished == false)
        #expect(asyncUpsert?.transcriptPath == "/tmp/claude-proj/sess-1/subagents/agent-adad2916.jsonl")

        // 3. Child JSONL tool activity & AskUserQuestion -> waitingInput
        let childReadLine = #"{"type":"assistant","agentId":"adad2916","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/repo/Sources/GhosttyRuntime.swift"}}]}}"#
        let childRead = adapter.parseSubagentTranscriptLine(childReadLine, subagentID: "adad2916", transcriptPath: "/tmp/sub.jsonl")
        let childReadUpdate = childRead.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(childReadUpdate?.status == .running)
        #expect(childReadUpdate?.activity == "Read GhosttyRuntime.swift")

        let childAskLine = #"{"type":"assistant","agentId":"adad2916","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t2","name":"AskUserQuestion","input":{}}]}}"#
        let childAsk = adapter.parseSubagentTranscriptLine(childAskLine, subagentID: "adad2916", transcriptPath: "/tmp/sub.jsonl")
        let childAskUpdate = childAsk.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(childAskUpdate?.status == .waitingInput)

        // 4. `<task-notification>` queue-operation finishes background subagent
        let notifLine = #"{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>adad2916</task-id>\n<tool-use-id>toolu_01bg</tool-use-id>\n<status>completed</status>\n<summary>Found all APIs</summary>\n</task-notification>"}"#
        let notifEvents = parser.parseMainTranscriptLine(notifLine)
        let notifUpdate = notifEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(notifUpdate?.id == "adad2916")
        #expect(notifUpdate?.aliasIDs == ["toolu_01bg"])
        #expect(notifUpdate?.status == .idle)
        #expect(notifUpdate?.isFinished == true)
        #expect(notifUpdate?.isError == false)

        // 5. Synchronous Task tool completes on tool_result with error flag
        let syncSpawn = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_sync","name":"Task","input":{"subagent_type":"Plan","description":"Draft migration plan"}}]}}"#
        _ = parser.parseMainTranscriptLine(syncSpawn)
        let syncDone = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_sync","is_error":true,"content":"failed"}]}}"#
        let syncEvents = parser.parseMainTranscriptLine(syncDone)
        let syncUpdate = syncEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(syncUpdate?.id == "toolu_sync")
        #expect(syncUpdate?.isFinished == true)
        #expect(syncUpdate?.isError == true)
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
        #expect(pending?.status == .running)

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
        #expect(askUpdate?.status == .waitingInput)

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

    @Test("CodexLogAdapter & PiLogAdapter parse subagents, statuses, and Codex session_meta discovery")
    func codexAndPiAdapters() throws {
        // Codex
        let codex = CodexLogAdapter()
        let codexParser = codex.makeSessionParser(mainTranscriptPath: "")

        let codexStart = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
        #expect(codexParser.parseMainTranscriptLine(codexStart) == [.sessionStatus(.running)])

        let codexSpawn = #"{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call_1","arguments":"{\"agent_type\":\"worker\",\"message\":\"Run swift test\"}"}}"#
        let codexSpawnEvents = codexParser.parseMainTranscriptLine(codexSpawn)
        let spawned = codexSpawnEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(spawned?.id == "call_1")
        #expect(spawned?.name == "worker")
        #expect(spawned?.task == "Run swift test")

        let codexOut = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_1","output":"{\"agent_id\":\"thread_9\",\"nickname\":\"worker-1\"}"}}"#
        let codexOutEvents = codexParser.parseMainTranscriptLine(codexOut)
        let bound = codexOutEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(bound?.id == "thread_9")
        #expect(bound?.aliasIDs == ["call_1"])
        #expect(bound?.isFinished == false)

        let codexClose = #"{"type":"event_msg","payload":{"type":"collab_close_end","receiver_thread_id":"thread_9"}}"#
        let closedEvents = codexParser.parseMainTranscriptLine(codexClose)
        let closed = closedEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(closed?.id == "thread_9")
        #expect(closed?.isFinished == true)

        // Codex discovery in temporary CODEX_HOME
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-codex-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }
        let comps = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        let dayDir = tempHome.appendingPathComponent(
            String(format: "sessions/%04d/%02d/%02d", comps.year!, comps.month!, comps.day!),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
        let rolloutURL = dayDir.appendingPathComponent("rollout-test.jsonl")
        try #"{"type":"session_meta","payload":{"id":"s1","cwd":"/Users/dev/Mewty"}}"#
            .appending("\n")
            .write(to: rolloutURL, atomically: true, encoding: .utf8)
        let discovered = codex.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: "/Users/dev/Mewty",
                codexHomeDir: tempHome.path,
                homeDirectory: tempHome
            )
        )
        #expect(discovered?.standardizedFileURL.path == rolloutURL.standardizedFileURL.path)

        // Pi
        let pi = PiLogAdapter()
        let piParser = pi.makeSessionParser(mainTranscriptPath: "")
        let piCall = #"{"type":"message","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"toolCall","id":"pi_1","name":"subagent","arguments":{"agent":"reviewer","task":"Check Phase 3 diff"}}]}}"#
        let piCallEvents = piParser.parseMainTranscriptLine(piCall)
        let piSub = piCallEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(piSub?.id == "pi_1")
        #expect(piSub?.name == "reviewer")
        #expect(piSub?.task == "Check Phase 3 diff")
        #expect(piSub?.status == .running)

        let piResult = #"{"type":"message","message":{"role":"toolResult","toolCallId":"pi_1","isError":false,"content":[{"type":"text","text":"ok"}]}}"#
        let piResEvents = piParser.parseMainTranscriptLine(piResult)
        let piDone = piResEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(piDone?.id == "pi_1")
        #expect(piDone?.isFinished == true)
        #expect(piDone?.isError == false)
    }

    // MARK: - 2. SubagentTracker Integration Tests (Hooks + kqueue JSONL + Auto-Collapse + FD Hygiene)

    @Test("SubagentTracker fuses Hook + main JSONL + dynamic subagent directory without duplicates, auto-collapses on completion, and closes all fds")
    @MainActor
    func trackerFusesHooksAndKqueueLogsWithoutDuplicates() async throws {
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
        var discoveredPrompts: [PromptHistoryEntry] = []
        tracker.onPromptsDiscovered = { discoveredPrompts.append(contentsOf: $0) }
        tracker.watchMainTranscript(path: mainJSONL.path, agentKind: .claude, extractPrompts: true)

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
        #expect(tracker.nodes[0].status == .running)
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
        #expect(tracker.watchedChildPaths.contains(childURL.resolvingSymlinksInPath().path))

        // 3. Hook `SubagentStart` for same `a99` must also NOT create a duplicate!
        tracker.applyHookEvent(HookEvent(
            agent: .claude,
            event: .subagentStart,
            subagent: HookSubagentPayload(id: "a99", name: "Explore", state: .running, transcriptPath: childURL.path)
        ))
        #expect(tracker.nodes.count == 1)

        // 4. Child JSONL emits AskUserQuestion -> subagent highlights as `.waitingInput`
        let childFH = try FileHandle(forWritingTo: childURL)
        try childFH.seekToEnd()
        childFH.write(Data((#"{"type":"assistant","agentId":"a99","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"c2","name":"AskUserQuestion","input":{}}]}}"# + "\n").utf8))
        try childFH.close()

        for _ in 0 ..< 60 {
            if tracker.nodes.first?.status == .waitingInput { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(tracker.nodes[0].status == .waitingInput)
        #expect(tracker.hasWaitingSubagent == true)

        // 5. Hook `SubagentStop` marks `a99` done -> detaches child watcher AND auto-collapses!
        tracker.applyHookEvent(HookEvent(
            agent: .claude,
            event: .subagentStop,
            subagent: HookSubagentPayload(id: "a99", name: "Explore", state: .done)
        ))
        try fh.close()

        #expect(tracker.nodes[0].status == .idle)
        #expect(tracker.nodes[0].isFinished == true)
        #expect(tracker.watchedChildPaths.isEmpty)
        #expect(tracker.isExpanded == false) // auto-collapsed!

        // 6. User manually expands (`⌘⇧E`) -> stays pinned open!
        tracker.toggleExpanded()
        #expect(tracker.isExpanded == true)

        // 7. Stop tracker -> ZERO leaked fds!
        tracker.stop()
        #expect(openFDPaths(prefix: tempDir.path).isEmpty)
    }

    // MARK: - 3. Collapsible Tree UI, Keyboard Toggle & Terminal Non-Occlusion Tests

    @Test("TabRailView renders hierarchical subagent tree, toggles with ⌘⇧E without encroaching on terminal stage, and surfaces waiting subagents in Inbox")
    @MainActor
    func railViewCollapsibleTreeAndNonOcclusion() throws {
        final class SubagentStubSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory = "/tmp/Mewty"
            var resolvedWorkingDirectory = "/tmp/Mewty"
            var projectName = "Mewty"
            var gitBranch: String? = "main"
            var agentKind: AgentKind = .claude
            var status: AgentStatus = .running
            var displayTitle = "Mewty · claude"
            var ttyName: String?
            var foregroundPID: pid_t?
            var trackedAgentPID: pid_t?
            var sessionID: String? = "sess-ui"
            var transcriptPath: String?
            var promptHistory: [PromptHistoryEntry] = []
            var latestNotification: String?
            var hasUnreadNotification = false
            var isTabSelected = true
            var subagents: [SubagentNode] = []
            var isSubagentTreeExpanded = true
            var hasExited = false
            var onChange: ((any TabSessionProviding) -> Void)?
            var onExited: ((any TabSessionProviding) -> Void)?

            func applyHookEvent(_: HookEvent) {}
            func markNotificationsRead() { hasUnreadNotification = false }
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let stub = SubagentStubSession()
        let t0 = Date(timeIntervalSince1970: 1000)
        stub.subagents = [
            SubagentNode(id: "root-1", name: "Explore", task: "Inspect libghostty", status: .running, startedAt: t0, updatedAt: t0),
            SubagentNode(id: "child-1", parentID: "root-1", name: "Grep", task: "Find C APIs", status: .waitingInput, startedAt: t0 + 1, updatedAt: t0 + 1),
            SubagentNode(id: "root-2", name: "Reviewer", task: "Check memory footprint", status: .idle, isFinished: true, startedAt: t0 + 2, updatedAt: t0 + 2),
        ]

        // Verify flattened tree ordering & nesting depth.
        let tree = stub.subagents.flattenedTreeItems()
        #expect(tree.map(\.node.id) == ["root-1", "child-1", "root-2"])
        #expect(tree.map(\.depth) == [0, 1, 0])
        #expect(tree.map(\.isLastSibling) == [false, true, true])

        let store = TabStore { _ in stub }
        let controller = MainWindowController(tabStore: store)
        defer { controller.close() }

        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        let stageWidthExpanded = controller.stageView.frame.width
        let railWidthExpanded = controller.railView.frame.width

        // Expanded tree renders all 3 subagent rows in depth-first order.
        #expect(controller.railView.visibleSubagentIDsForTesting == ["root-1", "child-1", "root-2"])
        // Attention count includes tab because child-1 is waitingInput!
        #expect(store.attentionCount == 1)

        // Toggle via `⌘⇧E` action (`MainWindowController.toggleSubagentTree`): collapses subagent rows.
        controller.toggleSubagentTree(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(stub.isSubagentTreeExpanded == false)
        #expect(controller.railView.visibleSubagentIDsForTesting.isEmpty)

        // Terminal viewport width must remain 100% untouched (zero occlusion).
        #expect(controller.stageView.frame.width == stageWidthExpanded)
        #expect(controller.railView.frame.width == railWidthExpanded)

        // Toggle again re-expands all 3 subagent rows cleanly.
        controller.toggleSubagentTree(nil)
        #expect(stub.isSubagentTreeExpanded == true)
        #expect(controller.railView.visibleSubagentIDsForTesting == ["root-1", "child-1", "root-2"])

        // Inbox mode shows only active subagents (`root-1` running + `child-1` waitingInput), hiding finished `root-2`.
        controller.railView.setInboxMode(true)
        #expect(controller.railView.visibleSubagentIDsForTesting == ["root-1", "child-1"])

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
        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .running,
            sessionID: "sess-term",
            transcriptPath: mainLog.path
        ))

        for _ in 0 ..< 50 {
            if !openFDPaths(prefix: tempDir.path).isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!openFDPaths(prefix: tempDir.path).isEmpty)

        // Terminating tab immediately releases all kqueue file & directory descriptors.
        session.terminate()
        #expect(openFDPaths(prefix: tempDir.path).isEmpty)
    }

    // MARK: - 4. Out-of-Band & Transcript Session Title Extraction (Agy, Codex, Claude, Pi)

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
                homeDirectory: tempHome,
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
        var receivedTitles: [(title: String, origin: SubagentTracker.EventOrigin)] = []
        tracker.onSessionTitleFromLog = { title, origin in
            receivedTitles.append((title, origin))
        }
        tracker.watchMainTranscript(path: mainTranscript.path, agentKind: .agy, extractPrompts: false)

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
        tracker.stop()
        #expect(openFDPaths(prefix: tempHome.path).isEmpty)
    }

    @Test("CodexLogAdapter reads session_index.jsonl and state_*.sqlite titles, and Claude/Pi parsers emit .sessionTitle")
    @MainActor
    func codexClaudePiSessionTitles() async throws {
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

        // 3. Codex session_index.jsonl & state_*.sqlite fallback + live kqueue update
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-codex-titles-\(UUID().uuidString)", isDirectory: true)
        let sessionDir = tempHome.appendingPathComponent("sessions/2026/12/29", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let threadID = "019c1234-5678-7000-8000-abcdef123456"
        let rolloutURL = sessionDir.appendingPathComponent("rollout-2026-12-29-\(threadID).jsonl")
        try #"{"type":"session_meta","payload":{"id":"\#(threadID)","cwd":"/Users/dev/Mewty"}}"#
            .appending("\n")
            .write(to: rolloutURL, atomically: true, encoding: .utf8)

        let codex = CodexLogAdapter()

        // Fallback to state_5.sqlite when session_index.jsonl does not exist yet
        let stateDBURL = tempHome.appendingPathComponent("state_5.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(stateDBURL.path, &db) == SQLITE_OK)
        let createSQL = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT NOT NULL);
        INSERT INTO threads (id, title) VALUES ('\(threadID)', 'SQLite Codex Title');
        """
        #expect(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        db = nil
        #expect(codex.readSessionTitle(forMainTranscriptPath: rolloutURL.path) == "SQLite Codex Title")

        // session_index.jsonl takes precedence & picks the latest entry for threadID
        let indexURL = tempHome.appendingPathComponent("session_index.jsonl")
        let initialIndex = """
        {"id":"\(threadID)","thread_name":"Initial Codex Thread","updated_at":"2026-12-29T01:00:00Z"}
        {"id":"other-thread","thread_name":"Unrelated","updated_at":"2026-12-29T01:01:00Z"}
        """ + "\n"
        try initialIndex.write(to: indexURL, atomically: true, encoding: .utf8)
        #expect(codex.readSessionTitle(forMainTranscriptPath: rolloutURL.path) == "Initial Codex Thread")

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        var titles: [String] = []
        tracker.onSessionTitleFromLog = { title, _ in titles.append(title) }
        tracker.watchMainTranscript(path: rolloutURL.path, agentKind: .codex, extractPrompts: false)

        for _ in 0 ..< 80 {
            if titles.contains("Initial Codex Thread") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(titles.last == "Initial Codex Thread")

        let fh = try FileHandle(forWritingTo: indexURL)
        try fh.seekToEnd()
        fh.write(Data((#"{"id":"\#(threadID)","thread_name":"Renamed Codex Thread","updated_at":"2026-12-29T01:05:00Z"}"# + "\n").utf8))
        try fh.close()

        for _ in 0 ..< 100 {
            if titles.last == "Renamed Codex Thread" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(titles.last == "Renamed Codex Thread")

        tracker.stop()
        #expect(openFDPaths(prefix: tempHome.path).isEmpty)
    }
}

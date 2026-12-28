import AppKit
import Darwin
import Foundation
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
        var state = AdapterParseState(mainTranscriptPath: mainPath)

        #expect(adapter.subagentsDirectory(forMainTranscriptPath: mainPath) == "/tmp/claude-proj/sess-1/subagents")
        #expect(adapter.subagentID(forSubagentFileName: "agent-adad2916.jsonl") == "adad2916")
        #expect(adapter.subagentID(forSubagentFileName: "agent-adad2916.meta.json") == "adad2916")
        #expect(adapter.isSubagentMetadataFile("agent-adad2916.meta.json") == true)
        #expect(adapter.isSubagentMetadataFile("agent-adad2916.jsonl") == false)

        // 1. Spawn background Agent tool_use
        let spawnLine = #"{"type":"assistant","timestamp":"2026-12-28T13:00:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_01bg","name":"Agent","input":{"subagent_type":"Explore","description":"Analyze libghostty API","run_in_background":true}}]}}"#
        let spawnEvents = adapter.parseMainTranscriptLine(spawnLine, state: &state)
        let spawnUpsert = spawnEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(spawnUpsert?.id == "toolu_01bg")
        #expect(spawnUpsert?.name == "Explore")
        #expect(spawnUpsert?.task == "Analyze libghostty API")
        #expect(spawnUpsert?.status == .running)
        #expect(spawnUpsert?.isFinished == false)

        // 2. Async launch tool_result binds real agentId & keeps running!
        let asyncResultLine = #"{"type":"user","timestamp":"2026-12-28T13:00:01Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01bg","content":"launched"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"adad2916","description":"Analyze libghostty API"}}"#
        let asyncEvents = adapter.parseMainTranscriptLine(asyncResultLine, state: &state)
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
        let notifEvents = adapter.parseMainTranscriptLine(notifLine, state: &state)
        let notifUpdate = notifEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(notifUpdate?.id == "adad2916")
        #expect(notifUpdate?.aliasIDs == ["toolu_01bg"])
        #expect(notifUpdate?.status == .idle)
        #expect(notifUpdate?.isFinished == true)
        #expect(notifUpdate?.isError == false)

        // 5. Synchronous Task tool completes on tool_result with error flag
        let syncSpawn = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_sync","name":"Task","input":{"subagent_type":"Plan","description":"Draft migration plan"}}]}}"#
        _ = adapter.parseMainTranscriptLine(syncSpawn, state: &state)
        let syncDone = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_sync","is_error":true,"content":"failed"}]}}"#
        let syncEvents = adapter.parseMainTranscriptLine(syncDone, state: &state)
        let syncUpdate = syncEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(syncUpdate?.id == "toolu_sync")
        #expect(syncUpdate?.isFinished == true)
        #expect(syncUpdate?.isError == true)
    }

    @Test("AgyLogAdapter parses real invoke_subagent, conversationId binding, swarm, and manage_subagents kill")
    func agyAdapterLifecycle() throws {
        let adapter = AgyLogAdapter()
        let mainPath = "/Users/dev/.gemini/antigravity-cli/brain/parent-1/.system_generated/logs/transcript.jsonl"
        var state = AdapterParseState(mainTranscriptPath: mainPath)

        // 1. PLANNER_RESPONSE invoke_subagent (double-quoted JSON string args matching real agy logs)
        let invokeLine = #"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Codebase Researcher\"","TypeName":"\"research\"","Prompt":"\"Audit GhosttyRuntime.swift\""}}]}"#
        let invokeEvents = adapter.parseMainTranscriptLine(invokeLine, state: &state)
        let pending = invokeEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(pending?.name == "Codebase Researcher")
        #expect(pending?.task == "Audit GhosttyRuntime.swift")
        #expect(pending?.status == .running)

        // 2. GENERIC "Created the following subagent:" binds real conversationId & sibling transcript path
        let createdLine = #"{"type":"GENERIC","status":"DONE","content":"Created At: 2026-12-28\nCreated the following subagent:\n{\n  \"conversationId\": \"sub-conv-99\",\n  \"role\": \"Codebase Researcher\",\n  \"type\": \"research\"\n}"}"#
        let createdEvents = adapter.parseMainTranscriptLine(createdLine, state: &state)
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
        let swarmEvents = adapter.parseMainTranscriptLine(swarmLine, state: &state)
        let swarmIDs = swarmEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u.id }; return nil }
        #expect(swarmIDs == ["audit-1", "audit-2"])

        // 5. manage_subagents kill_all
        let killAllLine = #"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill_all\""}}]}"#
        let killAllEvents = adapter.parseMainTranscriptLine(killAllLine, state: &state)
        #expect(killAllEvents.contains { if case .subagentMarkAllFinished = $0 { return true }; return false })
    }

    @Test("CodexLogAdapter & PiLogAdapter parse subagents, statuses, and Codex session_meta discovery")
    func codexAndPiAdapters() throws {
        // Codex
        let codex = CodexLogAdapter()
        var codexState = AdapterParseState()

        let codexStart = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
        #expect(codex.parseMainTranscriptLine(codexStart, state: &codexState) == [.sessionStatus(.running)])

        let codexSpawn = #"{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call_1","arguments":"{\"agent_type\":\"worker\",\"message\":\"Run swift test\"}"}}"#
        let codexSpawnEvents = codex.parseMainTranscriptLine(codexSpawn, state: &codexState)
        let spawned = codexSpawnEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(spawned?.id == "call_1")
        #expect(spawned?.name == "worker")
        #expect(spawned?.task == "Run swift test")

        let codexOut = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_1","output":"{\"agent_id\":\"thread_9\",\"nickname\":\"worker-1\"}"}}"#
        let codexOutEvents = codex.parseMainTranscriptLine(codexOut, state: &codexState)
        let bound = codexOutEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(bound?.id == "thread_9")
        #expect(bound?.aliasIDs == ["call_1"])
        #expect(bound?.isFinished == false)

        let codexClose = #"{"type":"event_msg","payload":{"type":"collab_close_end","receiver_thread_id":"thread_9"}}"#
        let closedEvents = codex.parseMainTranscriptLine(codexClose, state: &codexState)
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
            workingDirectory: "/Users/dev/Mewty",
            claudeConfigDir: nil,
            codexHomeDir: tempHome.path,
            homeDirectory: tempHome
        )
        #expect(discovered?.standardizedFileURL.path == rolloutURL.standardizedFileURL.path)

        // Pi
        let pi = PiLogAdapter()
        var piState = AdapterParseState()
        let piCall = #"{"type":"message","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"toolCall","id":"pi_1","name":"subagent","arguments":{"agent":"reviewer","task":"Check Phase 3 diff"}}]}}"#
        let piCallEvents = pi.parseMainTranscriptLine(piCall, state: &piState)
        let piSub = piCallEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(piSub?.id == "pi_1")
        #expect(piSub?.name == "reviewer")
        #expect(piSub?.task == "Check Phase 3 diff")
        #expect(piSub?.status == .running)

        let piResult = #"{"type":"message","message":{"role":"toolResult","toolCallId":"pi_1","isError":false,"content":[{"type":"text","text":"ok"}]}}"#
        let piResEvents = pi.parseMainTranscriptLine(piResult, state: &piState)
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
            var foregroundPid: pid_t?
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
}

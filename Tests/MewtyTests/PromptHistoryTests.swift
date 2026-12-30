import AppKit
import Foundation
@testable import GhosttyTerminal
import SQLite3
import Testing
@testable import MewtyCore

@Suite("GitInfoReader & PromptTranscriptReader")
struct PromptHistoryTests {
    @Test("GitInfoReader parses branches, tags, detached SHAs, and live Mewty repo HEAD")
    func parsesGitHeadAndReadsLiveRepo() {
        #expect(GitInfoReader.parseHeadContents("ref: refs/heads/main\n") == "main")
        #expect(GitInfoReader.parseHeadContents("ref: refs/heads/feat/otty-sidebar\n") == "feat/otty-sidebar")
        #expect(GitInfoReader.parseHeadContents("ref: refs/tags/v0.2.0\n") == "v0.2.0")
        #expect(GitInfoReader.parseHeadContents("213453f9abcdef1234567890abcdef1234567890\n") == "213453f")
        #expect(GitInfoReader.parseHeadContents("not-a-commit-sha\n") == nil)
        #expect(GitInfoReader.parseHeadContents("   \n") == nil)

        // Verify zero-subprocess read on the live repository itself.
        let cwd = FileManager.default.currentDirectoryPath
        let liveInfo = GitInfoReader.read(for: cwd)
        #expect(liveInfo != nil)
        #expect(liveInfo?.branch != nil)
    }

    @Test("Log adapters extract real Claude user prompts while filtering tool_result, sidechains, and internal tags")
    func extractsClaudePromptsCleanly() {
        let jsonl = """
        {"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":"Implement Otty right sidebar with prompt jump"}}
        {"type":"assistant","uuid":"a1","message":{"role":"assistant","content":[{"type":"text","text":"Sure!"}]}}
        {"type":"user","uuid":"u2","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}
        {"type":"user","uuid":"u3","isSidechain":true,"message":{"role":"user","content":"Subagent sidechain prompt"}}
        {"type":"user","uuid":"u4","isSidechain":false,"message":{"role":"user","content":"<local-command-caveat>internal</local-command-caveat>"}}
        {"type":"user","uuid":"u5","isSidechain":false,"message":{"role":"user","content":[{"type":"text","text":"Add hover buttons to tabs"}]}}
        """

        let prompts = prompts(in: jsonl, of: .claude)
        #expect(prompts.count == 2)
        #expect(prompts[0].id == "u1")
        #expect(prompts[0].text == "Implement Otty right sidebar with prompt jump")
        #expect(prompts[1].id == "u5")
        #expect(prompts[1].text == "Add hover buttons to tabs")
    }

    @Test("Log adapters extract Pi and Agy user prompts")
    func extractsPiAndAgyPrompts() {
        let piLine = #"{"type":"message","id":"p1","message":{"role":"user","content":"Refactor TabRailView"}}"#
        let piEntry = prompts(in: piLine, of: .pi).first
        #expect(piEntry?.id == "p1")
        #expect(piEntry?.text == "Refactor TabRailView")
        #expect(piEntry?.agentKind == .pi)

        let agyLine = #"{"id":"g1","role":"user","content":"<USER_REQUEST>\n继续phase2\n</USER_REQUEST>"}"#
        let agyEntry = prompts(in: agyLine, of: .agy).first
        #expect(agyEntry?.text == "继续phase2")
        #expect(agyEntry?.agentKind == .agy)
    }

    @Test("TerminalSession extracts live input prompt from screen tail while ignoring status bars and short y/n")
    @MainActor
    func extractsLivePromptFromScreenTail() {
        let claudeScreen = """
        Some previous assistant response
        ────────────────────────────────────────
        ❯ Fix the hover alignment on DetailsPanelView
        ────────────────────────────────────────
          shift+tab to cycle · esc to interrupt
        """
        #expect(
            TerminalSession.extractInputPrompt(fromScreenTail: claudeScreen, agentKind: .claude)
                == "Fix the hover alignment on DetailsPanelView"
        )

        let shellScreen = """
        ~/Developer/sandbox/mewty main ❯ swift test --filter Hook
        """
        #expect(
            TerminalSession.extractInputPrompt(fromScreenTail: shellScreen, agentKind: .shell)
                == "swift test --filter Hook"
        )

        let confirmScreen = "❯ y\n"
        #expect(TerminalSession.extractInputPrompt(fromScreenTail: confirmScreen, agentKind: .claude) == nil)
    }

    @Test("SubagentTracker incrementally tails appended JSONL prompts via kqueue EVFILT_VNODE")
    @MainActor
    func kqueueTranscriptWatcherStreamsAppendedPrompts() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-prompts-\(UUID().uuidString).jsonl")
        let initialLine = #"{"type":"user","uuid":"p1","isSidechain":false,"message":{"role":"user","content":"First prompt"}}"# + "\n"
        try initialLine.write(to: tempURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        var received: [PromptHistoryEntry] = []
        follower.onPrompts = { entries in
            received.append(contentsOf: entries)
        }
        follower.follow(transcriptPath: tempURL.path, agentKind: .claude)
        defer { follower.stop() }

        for _ in 0 ..< 50 {
            if received.count >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(received.map(\.text) == ["First prompt"])

        // Append a second prompt and confirm kqueue VNODE delivers only the incremental line.
        let handle = try FileHandle(forWritingTo: tempURL)
        try handle.seekToEnd()
        let secondLine = #"{"type":"user","uuid":"p2","isSidechain":false,"message":{"role":"user","content":"Second prompt"}}"# + "\n"
        handle.write(Data(secondLine.utf8))
        try handle.close()

        for _ in 0 ..< 50 {
            if received.count >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(received.map(\.text) == ["First prompt", "Second prompt"])
    }

    @Test("PromptHistoryEntry generates CJK-width-aware fallback search needles and deduplicates live hints against transcript entries")
    @MainActor
    func searchNeedlesAndAuthoritativePromptMerging() {
        let longCJK = PromptHistoryEntry(
            id: "cjk-1",
            text: "目前的prompt的显示机制是什么，感觉不够优雅，cd等命令也显示出来了，另外我打了一半的prompt也会出现，点击prompt也不会高亮跳转",
            source: .transcript,
            agentKind: .agy
        )
        let needles = longCJK.searchNeedles
        #expect(needles.count == 3)
        #expect(TerminalScreenTextHelper.displayColumnWidth(of: needles[0]) <= 48)
        #expect(TerminalScreenTextHelper.displayColumnWidth(of: needles[1]) <= 26)
        #expect(TerminalScreenTextHelper.displayColumnWidth(of: needles[2]) <= 14)

        let controller = PromptHistoryController()
        // Recording a pending submission NEVER pollutes visible prompt history (eliminates half-typed / IME drafts).
        let pending = controller.recordPendingSubmission(
            fromScreenTail: "❯ 目前的prompt的显示",
            agentKind: .claude,
            anchorRow: 120
        )
        #expect(pending == "目前的prompt的显示")
        #expect(controller.entries.isEmpty)

        // When authoritative transcript arrives, live anchorRow hint attaches cleanly and duplicate IDs merge in place.
        let now = Date()
        let transcriptEntry = PromptHistoryEntry(
            id: "tr-1",
            text: "目前的prompt的显示机制是什么",
            timestamp: now,
            source: .transcript,
            anchorRow: nil,
            agentKind: .claude
        )
        #expect(controller.merge([transcriptEntry]) == true)
        #expect(controller.entries.count == 1)
        #expect(controller.entries[0].anchorRow == 120)

        let terminalDup = PromptHistoryEntry(
            id: "tr-1",
            text: "目前的prompt的显示机制是什么",
            timestamp: now.addingTimeInterval(0.1),
            source: .transcript,
            anchorRow: 125,
            agentKind: .claude
        )
        _ = controller.merge([terminalDup])
        #expect(controller.entries.count == 1)
        #expect(controller.entries[0].id == "tr-1")
        #expect(controller.entries[0].source == .transcript)
    }

    @Test("Prompts dropped from a full history do not come back when the log is read again")
    @MainActor
    func droppedPromptsStayAway() {
        let controller = PromptHistoryController()
        let prompts = (0 ..< 1500).map {
            PromptHistoryEntry(id: "p-\($0)", text: "Prompt \($0)", source: .transcript, agentKind: .claude)
        }
        for start in stride(from: 0, to: prompts.count, by: 50) {
            controller.merge(Array(prompts[start ..< start + 50]))
        }
        let kept = controller.entries.map(\.id)
        #expect(kept == prompts.suffix(200).map(\.id))
        #expect(!controller.merge(prompts))
        #expect(controller.entries.map(\.id) == kept)
    }

    @Test("Shell commands never pollute PromptHistory and live Ghostty jumpToPrompt scrolls & highlights CJK, wrapped, and repeated prompts")
    @MainActor
    func liveGhosttyPromptJumpAndHighlightTest() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 680, height: 320),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 680, height: 320))
        window.contentView = stage

        // Emit >100 lines so the earlier prompts are scrolled well off the top of the viewport.
        let tempScript = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-jump-test-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        printf 'PROMPT_ALPHA_START: 逐项检查目前的所有实现\\r\\n'
        printf 'REPEAT_TOKEN: 继续\\r\\n'
        i=1; while [ "$i" -le 35 ]; do printf 'filler-line-A-%02d\\r\\n' "$i"; i=$((i+1)); done
        printf '│ 很长的中文提示词被窄框折断第一段 │\\r\\n'
        printf '│ 第二段内容在这里 │\\r\\n'
        i=1; while [ "$i" -le 35 ]; do printf 'filler-line-B-%02d\\r\\n' "$i"; i=$((i+1)); done
        printf 'REPEAT_TOKEN: 继续\\r\\n'
        printf 'Assistant quoted PROMPT_ALPHA_START: 逐项检查目前的所有实现 below\\r\\n'
        i=1; while [ "$i" -le 35 ]; do printf 'filler-line-C-%02d\\r\\n' "$i"; i=$((i+1)); done
        printf 'BOTTOM_MARKER_END\\r\\n'
        sleep 60
        """
        try script.write(to: tempScript, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempScript) }

        let session = TerminalSession(
            profile: TabLaunchProfile(
                agentKind: .shell,
                command: "/bin/sh \(tempScript.path)",
                workingDirectory: "/tmp"
            )
        )
        defer { session.terminate() }

        stage.sync(sessions: [session], activeID: session.id)
        stage.layoutSubtreeIfNeeded()

        let deadline = Date().addingTimeInterval(3.0)
        var ready = false
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if let text = session.attachedSurface?.readScreenText(fromRow: 0),
               text.contains("BOTTOM_MARKER_END")
            {
                ready = true
                break
            }
        }
        #expect(ready == true)

        // Shell session must NOT record shell commands into promptHistory.
        #expect(session.promptHistory.isEmpty)

        // Add 4 authoritative transcript prompts (including stale anchorRow != nil).
        let pAlpha = PromptHistoryEntry(
            id: "p-alpha",
            text: "PROMPT_ALPHA_START: 逐项检查目前的所有实现",
            source: .transcript,
            anchorRow: 999, // intentionally stale/bottom anchorRow to prove search+highlight runs instead of blind scrollToRow!
            agentKind: .claude
        )
        let pRepeat1 = PromptHistoryEntry(
            id: "p-rep-1",
            text: "REPEAT_TOKEN: 继续",
            source: .transcript,
            agentKind: .claude
        )
        let pWrapped = PromptHistoryEntry(
            id: "p-wrapped",
            text: "很长的中文提示词被窄框折断第一段后面的文字在终端中被折到了下一行边框里",
            source: .transcript,
            agentKind: .claude
        )
        let pRepeat2 = PromptHistoryEntry(
            id: "p-rep-2",
            text: "REPEAT_TOKEN: 继续",
            source: .transcript,
            agentKind: .claude
        )
        #expect(session.mergePromptEntries([pAlpha, pRepeat1, pWrapped, pRepeat2]) == true)

        let surface = try #require(session.attachedSurface)
        let metrics = try #require(surface.size())
        let columns = Int(metrics.columns)
        let visibleCells = 0 ... (Int(metrics.rows) * columns - 1)

        // 1. Jumping to pAlpha (even though anchorRow is set AND assistant quoted it below!)
        // must scroll all the way up to the user's top prompt (near filler-line-A-01), NOT the bottom quote.
        #expect(session.jumpToPrompt(id: pAlpha.id) == true)
        var alphaAtTopVisible = false
        var lastAlphaViewport = ""
        for _ in 0 ..< 40 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            let viewportText = surface.readCells(visibleCells, columns: columns, viewport: true)?.text ?? ""
            lastAlphaViewport = viewportText
            if viewportText.contains("PROMPT_ALPHA_START") && viewportText.contains("filler-line-A-01") {
                alphaAtTopVisible = true
                break
            }
        }
        #expect(alphaAtTopVisible == true, "Expected pAlpha to jump to top user prompt near filler-line-A-01, got:\n\(lastAlphaViewport.prefix(300))")

        // 2. Jumping to wrapped CJK prompt whose full first line doesn't exist verbatim must fall back to shorter needle and jump!
        #expect(session.jumpToPrompt(id: pWrapped.id) == true)
        var wrappedVisible = false
        for _ in 0 ..< 40 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            let viewportText = surface.readCells(visibleCells, columns: columns, viewport: true)?.text ?? ""
            if viewportText.contains("很长的中文提示词被窄框折断第一段") {
                wrappedVisible = true
                break
            }
        }
        #expect(wrappedVisible == true)

        // 3. Repeated prompt disambiguation: pRepeat1 should land near filler-line-A-01, pRepeat2 near filler-line-C-01!
        #expect(session.jumpToPrompt(id: pRepeat1.id) == true)
        var repeat1NearTop = false
        var lastRepeat1Viewport = ""
        for _ in 0 ..< 40 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            let viewportText = surface.readCells(visibleCells, columns: columns, viewport: true)?.text ?? ""
            lastRepeat1Viewport = viewportText
            if viewportText.contains("REPEAT_TOKEN: 继续") && viewportText.contains("filler-line-A-01") {
                repeat1NearTop = true
                break
            }
        }
        #expect(repeat1NearTop == true, "Expected repeat1 near filler-line-A-01, got viewport:\n\(lastRepeat1Viewport.prefix(300))")

        #expect(session.jumpToPrompt(id: pRepeat2.id) == true)
        var repeat2NearBottom = false
        var lastRepeat2Viewport = ""
        for _ in 0 ..< 40 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            let viewportText = surface.readCells(visibleCells, columns: columns, viewport: true)?.text ?? ""
            lastRepeat2Viewport = viewportText
            if viewportText.contains("REPEAT_TOKEN: 继续") && viewportText.contains("filler-line-C-01") {
                repeat2NearBottom = true
                break
            }
        }
        #expect(repeat2NearBottom == true, "Expected repeat2 near filler-line-C-01, got viewport:\n\(lastRepeat2Viewport.prefix(300))")
    }

    @Test("MewtyTerminalView suppresses Return submission callbacks while IME marked text is active")
    @MainActor
    func imeMarkedTextReturnDoesNotFireSubmitCallbacks() throws {
        let view = MewtyTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        var willSubmitCount = 0
        var didSubmitCount = 0
        view.onWillSubmitReturnKey = { willSubmitCount += 1 }
        view.onSubmitReturnKey = { didSubmitCount += 1 }

        let returnEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: KeyCode.returnKey
        ))

        // While IME composition has marked text (e.g. Pinyin preedit), Return must NOT trigger submit callbacks.
        view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.hasMarkedText() == true)
        view.keyDown(with: returnEvent)
        #expect(willSubmitCount == 0)
        #expect(didSubmitCount == 0)

        // Once composition is cleared, plain Return fires submission callbacks normally.
        view.unmarkText()
        #expect(view.hasMarkedText() == false)
        view.keyDown(with: returnEvent)
        #expect(willSubmitCount == 1)
        #expect(didSubmitCount == 1)
    }

    @Test("Agy conversations that were started in one directory at once are told apart by who has them open")
    func agyDiscoversOpenConversation() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agy-open-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let brain = home.appendingPathComponent("brain", isDirectory: true)

        func makeConversation(_ id: String, _ firstLine: String) throws -> String {
            let logs = brain.appendingPathComponent("\(id)/.system_generated/logs", isDirectory: true)
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let log = logs.appendingPathComponent("transcript.jsonl")
            try (firstLine + "\n").write(to: log, atomically: true, encoding: .utf8)
            return PathUtils.canonicalPath(log.path)
        }
        let request = #"{"type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>hi</USER_REQUEST>"}"#
        let mine = try makeConversation("mine", request)
        let other = try makeConversation("other", request)
        _ = try makeConversation("child", #"{"type":"SYSTEM_MESSAGE","status":"DONE","content":"[Message] sender=mine content=go"}"#)
        // The other one is the latest that was started in the directory.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try ["mine", "other"].map { #"{"display":"hi","timestamp":\#(now),"workspace":"/w","conversationId":"\#($0)"}"# + "\n" }
            .joined().write(to: home.appendingPathComponent("history.jsonl"), atomically: true, encoding: .utf8)

        let open = PathUtils.canonicalPath(brain.path)
        func find(own: [String], others: [String] = [], sessionID: String? = nil, excluding: Set<String> = []) -> String? {
            let adapter = AgyLogAdapter { _ in
                (own.map { "\(open)/\($0)" } + [open, "/dev/null"], others.map { "\(open)/\($0)/scratch" })
            }
            return adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
                workingDirectory: "/w",
                sessionID: sessionID,
                agentDirectory: home,
                agentPID: 1,
                excludedTranscriptPaths: excluding,
                minimumCreationDate: Date().addingTimeInterval(-60)
            )).map { PathUtils.canonicalPath($0.path) }
        }

        #expect(find(own: []) == other)
        #expect(find(own: ["mine", "child", "mine/scratch"]) == mine)
        #expect(find(own: ["child"], others: ["other"]) == mine)
        #expect(find(own: [], others: ["other", "mine"]) == nil)
        #expect(find(own: ["mine"], excluding: [mine]) == other)
        // An exact ID occupied by another running Agy process must wait rather than steal it.
        #expect(find(own: [], others: ["other"], sessionID: "other") == nil)
        // When not occupied by another process, exact ID recovers even a file this tab previously left.
        let retiredAdapter = AgyLogAdapter { _ in ([], []) }
        let recovered = retiredAdapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: "/w",
            sessionID: "mine",
            isExactSessionID: true,
            agentDirectory: home,
            agentPID: 1,
            retiredTranscriptPaths: [mine],
            isResuming: true
        ))
        #expect(recovered.map { PathUtils.canonicalPath($0.path) } == mine)
    }

    @Test("The kernel tells which files a process has open")
    func openPaths() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = PathUtils.canonicalPath(directory.path)

        #expect(!ProcessInspector.openPaths(pid: getpid()).contains(path))
        let descriptor = open(path, O_RDONLY)
        #expect(ProcessInspector.openPaths(pid: getpid()).contains(path))
        close(descriptor)
        #expect(!ProcessInspector.openPaths(pid: getpid()).contains(path))
        #expect(ProcessInspector.openPaths(pid: -1).isEmpty)
        #expect(!ProcessInspector.otherInstances(of: getpid()).contains(getpid()))
    }

    @Test("AgyLogAdapter discovers short transcripts without workspace text via history.jsonl & conversation_summaries.db and streams prompts")
    @MainActor
    func agyDiscoversShortTranscriptViaHistoryAndSummariesDB() async throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agy-hist-\(UUID().uuidString)", isDirectory: true)
        let agyHome = tempHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let workspace = "/Users/dev/homelab/openwrt"
        let convID = "6eb081de-1677-4047-90e9-f7287dbec9be"
        let logsDir = agyHome
            .appendingPathComponent("brain/\(convID)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        // Transcript does NOT mention `/Users/dev/homelab/openwrt` anywhere in its body!
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")
        let transcriptText = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-28T16:01:38Z","content":"<USER_REQUEST>\\ntest1\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>\\nNow\\n</ADDITIONAL_METADATA>"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-28T16:01:38Z","content":"Received test1"}
        """ + "\n"
        try transcriptText.write(to: transcriptURL, atomically: true, encoding: .utf8)

        // 1. Tier 2: history.jsonl discovery (with epoch ms timestamp)
        let historyURL = agyHome.appendingPathComponent("history.jsonl")
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let historyLine = #"{"display":"test1","timestamp":"# + "\(nowMs)" + #","workspace":""# + workspace + #"","conversationId":""# + convID + #""}"# + "\n"
        try historyLine.write(to: historyURL, atomically: true, encoding: .utf8)

        let adapter = AgyLogAdapter()
        let cutoff = Date().addingTimeInterval(-10)
        let discoveredViaHistory = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                agentDirectory: tempHome.appendingPathComponent(".gemini/antigravity-cli"),
                minimumModificationDate: cutoff,
                minimumCreationDate: cutoff
            )
        )
        #expect(discoveredViaHistory.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(transcriptURL.path))

        // Verify SubagentTracker extracts `test1` from that exact Agy transcript!
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }
        var discoveredPrompts: [PromptHistoryEntry] = []
        follower.onPrompts = { discoveredPrompts.append(contentsOf: $0) }
        follower.follow(transcriptPath: try #require(discoveredViaHistory?.path), agentKind: .agy)
        for _ in 0 ..< 50 {
            if !discoveredPrompts.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(discoveredPrompts.map(\.text) == ["test1"])

        // 2. Tier 3: Remove history.jsonl and verify SQLite conversation_summaries.db fallback finds it too!
        try FileManager.default.removeItem(at: historyURL)
        let dbURL = agyHome.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        let createSQL = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            workspace_uris TEXT NOT NULL,
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            non_top_level NUMERIC NOT NULL DEFAULT 0,
            last_modified_time DATETIME NOT NULL
        );
        INSERT INTO conversation_summaries (conversation_id, workspace_uris, parent_conversation_id, non_top_level, last_modified_time)
        VALUES ('\(convID)', '["file://\(workspace)"]', '', 0, '2026-12-28 16:01:43+00:00');
        """
        #expect(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK)

        let discoveredViaDB = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                agentDirectory: tempHome.appendingPathComponent(".gemini/antigravity-cli"),
                minimumModificationDate: cutoff,
                minimumCreationDate: cutoff
            )
        )
        #expect(discoveredViaDB.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(transcriptURL.path))
    }

    @Test("Text to search a subagent by fits on a line, also in Chinese")
    @MainActor
    func needlesInChinese() throws {
        let cjkNode = SubagentNode(
            id: "sub-cjk-1",
            name: "架构审查员",
            task: "全面检查整个项目的并发安全模型以及跨会话隔离逻辑并输出完整修复清单和回归测试方案",
            activity: "Read TerminalSession.swift"
        )
        let needles = PromptHistoryController.searchNeedles(for: cjkNode)
        #expect(needles.count >= 4)
        let primary = try #require(needles.first)
        #expect(TerminalScreenTextHelper.displayColumnWidth(of: primary) <= 48)
        #expect(needles.contains("架构审查员"))
        #expect(needles.contains("sub-cjk-1"))
    }

    @Test("A subagent is searched by its task, or else by its name")
    @MainActor
    func searchQueryOfSubagent() {
        let withTask = SubagentNode(id: "id-1", name: "Explore", task: "Audit GhosttyRuntime lifecycle", state: .running)
        #expect(PromptHistoryController.searchQuery(for: withTask) == "Audit GhosttyRuntime lifecycle")
        let nameOnly = SubagentNode(id: "id-2", name: "Reviewer", state: .running)
        #expect(PromptHistoryController.searchQuery(for: nameOnly) == "Reviewer")
    }

    @Test("Emoji take two columns, and the prompt starts after the last marker")
    func emojiAndMarkers() {
        #expect(TerminalScreenTextHelper.displayColumnWidth(of: "🚀 ~/mewty ❯ git") == 16)
        #expect(TerminalScreenTextHelper.displayColumnWidth(of: "中文🚀") == 6)
        #expect(
            TerminalScreenTextHelper.extractSubmittedPromptLine(
                fromScreenTail: "~/proj → main ❯ git status"
            ) == "git status"
        )
    }

    @Test("The preview of a prompt has no escape sequences")
    func previewWithoutEscapes() {
        let ansiPrompt = PromptHistoryEntry(
            id: "ansi",
            text: "\u{1B}[32mhello\u{1B}[0m \u{1B}]0;title\u{07}world\u{08}!",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            source: .transcript,
            agentKind: .claude
        )
        #expect(ansiPrompt.preview == "hello world!")
    }
}

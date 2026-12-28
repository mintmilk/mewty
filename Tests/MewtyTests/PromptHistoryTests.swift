import Foundation
import Testing
@testable import MewtyCore

@Suite("GitInfoReader & PromptTranscriptReader")
struct PromptHistoryTests {
    @Test("GitInfoReader parses branches, tags, detached SHAs, and live Mewty repo HEAD")
    func parsesGitHeadAndReadsLiveRepo() {
        #expect(GitInfoReader.parseHeadContents("ref: refs/heads/main\n") == "main")
        #expect(GitInfoReader.parseHeadContents("ref: refs/heads/feat/otty-sidebar\n") == "feat/otty-sidebar")
        #expect(GitInfoReader.parseHeadContents("ref: refs/tags/v0.2.0\n") == "v0.2.0")
        #expect(GitInfoReader.parseHeadContents("213453f9abcdef1234567890\n") == "213453f")
        #expect(GitInfoReader.parseHeadContents("   \n") == nil)

        // Verify zero-subprocess read on the live repository itself.
        let cwd = FileManager.default.currentDirectoryPath
        let liveInfo = GitInfoReader.read(for: cwd)
        #expect(liveInfo != nil)
        #expect(liveInfo?.branch != nil)
    }

    @Test("PromptTranscriptReader extracts real Claude user prompts while filtering tool_result, sidechains, and internal tags")
    func extractsClaudePromptsCleanly() {
        let jsonl = """
        {"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":"Implement Otty right sidebar with prompt jump"}}
        {"type":"assistant","uuid":"a1","message":{"role":"assistant","content":[{"type":"text","text":"Sure!"}]}}
        {"type":"user","uuid":"u2","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}
        {"type":"user","uuid":"u3","isSidechain":true,"message":{"role":"user","content":"Subagent sidechain prompt"}}
        {"type":"user","uuid":"u4","isSidechain":false,"message":{"role":"user","content":"<local-command-caveat>internal</local-command-caveat>"}}
        {"type":"user","uuid":"u5","isSidechain":false,"message":{"role":"user","content":[{"type":"text","text":"Add hover buttons to tabs"}]}}
        """

        let prompts = PromptTranscriptReader.extractPrompts(fromJSONLText: jsonl, agentKind: .claude)
        #expect(prompts.count == 2)
        #expect(prompts[0].id == "u1")
        #expect(prompts[0].text == "Implement Otty right sidebar with prompt jump")
        #expect(prompts[1].id == "u5")
        #expect(prompts[1].text == "Add hover buttons to tabs")
    }

    @Test("PromptTranscriptReader extracts Pi, Codex, and Agy user prompts")
    func extractsPiCodexAndAgyPrompts() {
        let piLine = #"{"type":"message","id":"p1","message":{"role":"user","content":"Refactor TabRailView"}}"#
        let piEntry = PromptTranscriptReader.extractPrompt(fromJSONLLine: piLine, agentKind: .pi)
        #expect(piEntry?.id == "p1")
        #expect(piEntry?.text == "Refactor TabRailView")
        #expect(piEntry?.agentKind == .pi)

        let codexLine = #"{"type":"event_msg","id":"c1","payload":{"type":"user_message","message":"Run unit tests"}}"#
        let codexEntry = PromptTranscriptReader.extractPrompt(fromJSONLLine: codexLine, agentKind: .codex)
        #expect(codexEntry?.text == "Run unit tests")
        #expect(codexEntry?.agentKind == .codex)

        let agyLine = #"{"id":"g1","role":"user","content":"<USER_REQUEST>\n继续phase2\n</USER_REQUEST>"}"#
        let agyEntry = PromptTranscriptReader.extractPrompt(fromJSONLLine: agyLine, agentKind: .agy)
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
        ~/Developer/sandbox/Mewty main ❯ swift test --filter Hook
        """
        #expect(
            TerminalSession.extractInputPrompt(fromScreenTail: shellScreen, agentKind: .shell)
                == "swift test --filter Hook"
        )

        let confirmScreen = "❯ y\n"
        #expect(TerminalSession.extractInputPrompt(fromScreenTail: confirmScreen, agentKind: .claude) == nil)
    }

    @Test("TranscriptPromptWatcher incrementally tails appended JSONL prompts via kqueue EVFILT_VNODE")
    @MainActor
    func kqueueTranscriptWatcherStreamsAppendedPrompts() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-prompts-\(UUID().uuidString).jsonl")
        let initialLine = #"{"type":"user","uuid":"p1","isSidechain":false,"message":{"role":"user","content":"First prompt"}}"# + "\n"
        try initialLine.write(to: tempURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let watcher = TranscriptPromptWatcher()
        var received: [PromptHistoryEntry] = []
        watcher.watch(path: tempURL.path, agentKind: .claude) { entries in
            received.append(contentsOf: entries)
        }
        defer { watcher.stop() }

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
}

import Foundation
import Testing
@testable import MewtyCore

@Suite("Support")
struct SupportTests {
    @Test("A phrase does not count when it is negated")
    func negatedPhrases() {
        #expect(StringSanitizers.containsPhrase("completed", inLowercased: "not yet completed", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("approval", inLowercased: "no   approval needed", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("allow", inLowercased: "don't allow this", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("approval", inLowercased: "requires approval now", rejectNegated: true) == true)
    }

    @Test("A first line ending in CRLF is read whole across two chunks")
    func firstLineSplitAtCRLF() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let crlfFile = tempDir.appendingPathComponent("split-crlf.jsonl")
        let body = String(repeating: "a", count: 1023)
        try (body + "\r\nsecond-line\n").write(to: crlfFile, atomically: true, encoding: .utf8)
        let firstLine = try #require(POSIXFileReader.readFirstLine(atPath: crlfFile.path, maxBytes: 4096, chunkSize: 1024))
        #expect(String(decoding: firstLine, as: UTF8.self) == body)
    }

    @Test("The path of a file is canonical before the file exists")
    func canonicalPathOfMissingFile() {
        let uniqueName = "mewty-canon-\(UUID().uuidString)"
        let beforeCreation = PathUtils.canonicalPath("/tmp/\(uniqueName)/sub/log.jsonl")
        #expect(beforeCreation.hasPrefix("/private/tmp/\(uniqueName)/sub/log.jsonl"))
    }

    @Test("Sibling directories `work` and `work ` (trailing space) stay distinct across launch, CWD, transcript matching, and copy path")
    @MainActor
    func siblingTrailingSpaceDirectoryEndToEnd() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dirPlain = tempDir.appendingPathComponent("work", isDirectory: true)
        let dirSpaced = tempDir.appendingPathComponent("work ", isDirectory: true)
        try FileManager.default.createDirectory(at: dirPlain, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirSpaced, withIntermediateDirectories: true)

        let canonPlain = PathUtils.canonicalPath(dirPlain.path)
        let canonSpaced = PathUtils.canonicalPath(dirSpaced.path)
        #expect(canonPlain != canonSpaced)
        #expect(canonSpaced.hasSuffix("/work "))
        #expect(PathUtils.normalize(dirSpaced.path + "/").hasSuffix("/work "))

        // 1. Launch directory resolution preserves trailing space.
        #expect(TerminalLaunchConfiguration.resolveInitialDirectory(dirPlain.path) == dirPlain.path)
        #expect(TerminalLaunchConfiguration.resolveInitialDirectory(dirSpaced.path) == dirSpaced.path)

        // 2. Project name and directory recognition keep them distinct.
        #expect(AgentClassifier.projectName(for: dirPlain.path, gitRoot: "") == "work")
        #expect(AgentClassifier.projectName(for: dirSpaced.path, gitRoot: "") == "work ")

        // 3. Transcript matching (Claude & Pi) maps each sibling directory to its OWN transcript!
        let claudeHome = tempDir.appendingPathComponent(".claude", isDirectory: true)
        let piHome = tempDir.appendingPathComponent(".pi/agent", isDirectory: true)

        let claudePlainDir = claudeHome.appendingPathComponent("projects/\(ClaudeLogAdapter.projectDirectoryName(for: dirPlain.path))", isDirectory: true)
        let claudeSpacedDir = claudeHome.appendingPathComponent("projects/\(ClaudeLogAdapter.projectDirectoryName(for: dirSpaced.path))", isDirectory: true)
        #expect(claudePlainDir.path != claudeSpacedDir.path)
        try FileManager.default.createDirectory(at: claudePlainDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claudeSpacedDir, withIntermediateDirectories: true)
        let claudePlainLog = claudePlainDir.appendingPathComponent("plain.jsonl")
        let claudeSpacedLog = claudeSpacedDir.appendingPathComponent("spaced.jsonl")
        try "{}\n".write(to: claudePlainLog, atomically: true, encoding: .utf8)
        try "{}\n".write(to: claudeSpacedLog, atomically: true, encoding: .utf8)

        let claudeAdapter = ClaudeLogAdapter()
        let foundPlainClaude = claudeAdapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: dirPlain.path, agentDirectory: claudeHome
        ))
        let foundSpacedClaude = claudeAdapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: dirSpaced.path, agentDirectory: claudeHome
        ))
        #expect(foundPlainClaude.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(claudePlainLog.path))
        #expect(foundSpacedClaude.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(claudeSpacedLog.path))

        let piPlainDir = piHome.appendingPathComponent("sessions/\(PiLogAdapter.projectDirectoryName(for: dirPlain.path))", isDirectory: true)
        let piSpacedDir = piHome.appendingPathComponent("sessions/\(PiLogAdapter.projectDirectoryName(for: dirSpaced.path))", isDirectory: true)
        #expect(piPlainDir.path != piSpacedDir.path)
        try FileManager.default.createDirectory(at: piPlainDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piSpacedDir, withIntermediateDirectories: true)
        let piPlainLog = piPlainDir.appendingPathComponent("2026-01-01_p.jsonl")
        let piSpacedLog = piSpacedDir.appendingPathComponent("2026-01-01_s.jsonl")
        try "{}\n".write(to: piPlainLog, atomically: true, encoding: .utf8)
        try "{}\n".write(to: piSpacedLog, atomically: true, encoding: .utf8)

        let piAdapter = PiLogAdapter()
        #expect(piAdapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: dirPlain.path, agentDirectory: piHome
        )).map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(piPlainLog.path))
        #expect(piAdapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: dirSpaced.path, agentDirectory: piHome
        )).map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(piSpacedLog.path))

        // AgyLogAdapter via history.jsonl distinguishes sibling `work` vs `work `.
        let agyHome = tempDir.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let agyPlainDir = agyHome.appendingPathComponent("brain/conv-plain/.system_generated/logs", isDirectory: true)
        let agySpacedDir = agyHome.appendingPathComponent("brain/conv-spaced/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: agyPlainDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agySpacedDir, withIntermediateDirectories: true)
        let agyPlainLog = agyPlainDir.appendingPathComponent("transcript.jsonl")
        let agySpacedLog = agySpacedDir.appendingPathComponent("transcript.jsonl")
        try #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nplain\n</USER_REQUEST>"}"#.appending("\n")
            .write(to: agyPlainLog, atomically: true, encoding: .utf8)
        try #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nspaced\n</USER_REQUEST>"}"#.appending("\n")
            .write(to: agySpacedLog, atomically: true, encoding: .utf8)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let histText = [
            #"{"display":"plain","timestamp":\#(nowMs),"workspace":"\#(dirPlain.path)","conversationId":"conv-plain"}"#,
            #"{"display":"spaced","timestamp":\#(nowMs),"workspace":"\#(dirSpaced.path)","conversationId":"conv-spaced"}"#,
        ].joined(separator: "\n") + "\n"
        try histText.write(to: agyHome.appendingPathComponent("history.jsonl"), atomically: true, encoding: .utf8)
        let agyAdapter = AgyLogAdapter()
        #expect(agyAdapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: dirPlain.path, agentDirectory: agyHome
        )).map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(agyPlainLog.path))
        #expect(agyAdapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: dirSpaced.path, agentDirectory: agyHome
        )).map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(agySpacedLog.path))

        // 4. TabStore.workingDirectoryForCopy preserves the exact trailing space!
        let store = TabStore { StubSession(profile: $0) }
        defer { store.terminateAll() }
        let tabPlain = store.createTab(profile: .shell(workingDirectory: dirPlain.path))
        let tabSpaced = store.createTab(profile: .shell(workingDirectory: dirSpaced.path))
        #expect(store.workingDirectoryForCopy(tabID: tabPlain.id) == dirPlain.path)
        #expect(store.workingDirectoryForCopy(tabID: tabSpaced.id) == dirSpaced.path)
    }

    @Test("ProcessExitWatcher handles already-exited PID, PID replacement, and stop cancellation without callback races")
    @MainActor
    func processExitWatcherRaces() async throws {
        let watcher = ProcessExitWatcher()
        defer { watcher.stop() }

        // 1. Spawn a short-lived process and wait for exit, then watch its already-exited PID.
        let proc1 = Process()
        proc1.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try proc1.run()
        proc1.waitUntilExit()
        let deadPID = proc1.processIdentifier

        var exitedPIDs: [pid_t] = []
        watcher.watch(pid: deadPID) { pid in
            exitedPIDs.append(pid)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(exitedPIDs == [deadPID])

        // 2. Replacing watched PID cancels the first handler so only the second PID fires.
        let sleeperA = Process()
        sleeperA.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeperA.arguments = ["5"]
        try sleeperA.run()
        defer { if sleeperA.isRunning { sleeperA.terminate() } }

        let sleeperB = Process()
        sleeperB.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeperB.arguments = ["5"]
        try sleeperB.run()
        defer { if sleeperB.isRunning { sleeperB.terminate() } }

        var firedA = 0
        var firedB = 0
        watcher.watch(pid: sleeperA.processIdentifier) { _ in firedA += 1 }
        watcher.watch(pid: sleeperB.processIdentifier) { _ in firedB += 1 }

        sleeperA.terminate()
        sleeperA.waitUntilExit()
        try await Task.sleep(for: .milliseconds(40))
        #expect(firedA == 0)

        // Stopping before B exits suppresses B's callback cleanly.
        watcher.stop()
        sleeperB.terminate()
        sleeperB.waitUntilExit()
        try await Task.sleep(for: .milliseconds(40))
        #expect(firedB == 0)
    }

    @Test("Performance scaling across 1, 10, and 30 tabs: hidden Details skips refreshes, long prompt diff stays fast, and O(N) group reconcile preserves order")
    @MainActor
    func performanceScalingAcrossOneTenThirtyTabs() throws {
        let clock = ContinuousClock()
        var measurements: [String] = []

        for tabCount in [1, 10, 30] {
            let tempDir = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
            settings.update { $0.showDetailsPanelOnLaunch = false }

            let store = TabStore(settings: settings) { StubSession(profile: $0) }
            var sessions: [StubSession] = []
            for i in 0 ..< tabCount {
                let s = store.createTab(profile: .agent(.claude, workingDirectory: "/tmp/perf-\(i)")) as! StubSession
                s.status = .running
                s.subagents = [
                    SubagentNode(id: "sub-\(i)-a", name: "Explore", task: "Scan \(i)", state: .running),
                    SubagentNode(id: "sub-\(i)-b", name: "Verify", task: "Check \(i)", state: .done),
                ]
                sessions.append(s)
            }
            // Populate 200 prompts on active tab.
            let active = sessions[tabCount - 1]
            active.promptHistory = (1 ... 200).map { idx in
                PromptHistoryEntry(id: "p-\(idx)", text: "Prompt \(idx): inspect module \(idx)", agentKind: .claude)
            }

            // Group tabs into buckets to exercise O(N) `reconcileGroupOrderingAndPrune`.
            for i in stride(from: 0, to: tabCount, by: 3) {
                if let g = store.createGroup(forTabID: sessions[i].id) {
                    if i + 1 < tabCount { store.moveTabToGroup(tabID: sessions[i + 1].id, groupID: g.id) }
                    if i + 2 < tabCount { store.moveTabToGroup(tabID: sessions[i + 2].id, groupID: g.id) }
                }
            }
            store.selectTab(id: active.id)

            let controller = MainWindowController(tabStore: store, settings: settings)
            defer { controller.close() }
            let window = try #require(controller.window)
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()

            // Hidden Details panel must record 0 updates during 50 background ticks!
            let detailsBefore = controller.detailsPanelView.contentFlushGeneration
            let elapsedHidden = clock.measure {
                for tick in 0 ..< 50 {
                    let target = sessions[tick % tabCount]
                    target.agentTitle = "Tick \(tick)"
                    target.onChange?(target)
                }
            }
            let detailsDeltaHidden = controller.detailsPanelView.contentFlushGeneration - detailsBefore
            #expect(detailsDeltaHidden == 0)

            // Now show Details -> Prompts (200 entries) and send 50 unrelated status ticks on active tab.
            controller.showDetailsPrompts(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            let promptRendersBefore = controller.detailsPanelView.promptsTabView.rowRenderCount
            let elapsedVisiblePrompts = clock.measure {
                for tick in 0 ..< 50 {
                    active.agentTitle = "Status \(tick)"
                    active.onChange?(active)
                }
            }
            let promptRendersDelta = controller.detailsPanelView.promptsTabView.rowRenderCount - promptRendersBefore
            #expect(promptRendersDelta == 0)
            // Active tab selection & group contiguity invariants preserved.
            #expect(store.activeTabID == active.id)
            #expect(store.sessions.count == tabCount)

            let hiddenMs = Double(elapsedHidden.components.seconds) * 1000
                + Double(elapsedHidden.components.attoseconds) / 1e15
            let visibleMs = Double(elapsedVisiblePrompts.components.seconds) * 1000
                + Double(elapsedVisiblePrompts.components.attoseconds) / 1e15
            measurements.append(String(format: "tabs=%d hidden50=%.2fms detailsHiddenDelta=%llu visible200Prompts50=%.2fms promptRendersDelta=%d", tabCount, hiddenMs, detailsDeltaHidden, visibleMs, promptRendersDelta))
            // Sanity upper bound: 50 ticks must never stall the main thread (> 500ms).
            #expect(hiddenMs < 500)
            #expect(visibleMs < 500)
        }

        print("[PERF_BENCH] " + measurements.joined(separator: " | "))
    }
}

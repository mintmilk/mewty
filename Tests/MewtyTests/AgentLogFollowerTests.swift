import Foundation
import Testing
@testable import MewtyCore

/// Covers what `AgentLogFollower` reads from an agent's files and what `SubagentTracker` makes of it.
@Suite("Agent Log Follower & Subagent Tracker")
@MainActor
struct AgentLogFollowerTests {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    /// A Claude session on disk that tests write to like the agent would.
    private final class SessionFiles {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-follower-\(UUID().uuidString)", isDirectory: true)
        var transcript: URL { directory.appendingPathComponent("s.jsonl") }

        init() throws {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent("s/subagents"),
                withIntermediateDirectories: true
            )
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        func subagentLog(_ id: String) -> URL {
            directory.appendingPathComponent("s/subagents/agent-\(id).jsonl")
        }

        func append(_ lines: String..., to url: URL) throws {
            if !FileManager.default.fileExists(atPath: url.path) {
                try Data().write(to: url)
            }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
            try handle.close()
        }

        /// Claude Code replaces this file when a subagent starts, finishes, or is resumed, and only
        /// a finished one says so. A log written to does not change its directory; this does.
        func writeMetadata(_ id: String, finished: Bool, at date: Date) throws {
            let staged = directory.appendingPathComponent("staged")
            try Data((finished ? #"{"agentType":"Explore","finished":true}"# : #"{"agentType":"Explore"}"#).utf8).write(to: staged)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: staged.path)
            let target = directory.appendingPathComponent("s/subagents/agent-\(id).meta.json")
            #expect(rename(staged.path, target.path) == 0)
        }

        static func stamp(_ date: Date) -> String {
            ISO8601DateFormatter().string(from: date)
        }

        static func subagentReads(_ file: String, at date: Date) -> String {
            #"{"type":"assistant","timestamp":"\#(stamp(date))","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t","name":"Read","input":{"file_path":"/x/\#(file)"}}]}}"#
        }

        /// The message that opens a run, also one that resumes the subagent.
        static func subagentIsTold(_ text: String, at date: Date) -> String {
            #"{"type":"user","isMeta":true,"timestamp":"\#(stamp(date))","message":{"role":"user","content":"\#(text)"}}"#
        }

        static func launched(_ id: String) -> String {
            #"{"type":"user","timestamp":"2026-12-29T01:00:00Z","toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"\#(id)"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"call-\#(id)","content":"ok"}]}}"#
        }

        /// How a background task ended, as Claude Code words it.
        static func notice(_ id: String, _ status: String = "completed", result: String = "first") -> String {
            #"<task-notification>\n<task-id>\#(id)</task-id>\n<tool-use-id>call-\#(id)</tool-use-id>\n<status>\#(status)</status>\n<summary>\#(result)</summary>\n</task-notification>"#
        }

        /// A notice is queued when the task ends, and may leave the queue much later.
        static func queue(_ operation: String, _ notice: String, at date: Date) -> String {
            #"{"type":"queue-operation","operation":"\#(operation)","timestamp":"\#(stamp(date))","content":"\#(notice)"}"#
        }

        static func delivered(_ notices: String, at date: Date) -> String {
            #"{"type":"user","timestamp":"\#(stamp(date))","message":{"role":"user","content":"\#(notices)"}}"#
        }

        static func prompt(_ text: String) -> String {
            #"{"type":"user","uuid":"\#(text)","message":{"role":"user","content":"\#(text)"}}"#
        }

        static func subagentTurnEnded(at time: String) -> String {
            #"{"type":"assistant","timestamp":"\#(time)","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}"#
        }

        static func subagentAsks(at time: String) -> String {
            #"{"type":"assistant","timestamp":"\#(time)","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t","name":"AskUserQuestion","input":{}}]}}"#
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    // MARK: - Reading Files

    @Test("A subagent that finished once and now asks something is read once, not over and over")
    func resumedSubagentIsReadOnce() async throws {
        let files = try SessionFiles()
        try files.append(SessionFiles.launched("a"), to: files.transcript)
        try files.append(
            SessionFiles.subagentTurnEnded(at: "2026-12-29T01:01:00Z"),
            SessionFiles.subagentAsks(at: "2026-12-29T01:02:00Z"),
            to: files.subagentLog("a")
        )

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }
        var changes = 0
        tracker.onChange = { changes += 1 }
        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude)
        try await waitUntil { tracker.nodes.first?.state == .waitingInput }

        try await Task.sleep(for: .milliseconds(100))
        let settled = changes
        try await Task.sleep(for: .milliseconds(200))
        #expect(changes == settled)
        #expect(tracker.nodes.map(\.state) == [.waitingInput])
    }

    /// A subagent that ran from `began` to a minute later and was reported finished.
    private func followFinishedSubagent(
        in files: SessionFiles,
        began: Date
    ) async throws -> (tracker: SubagentTracker, follower: AgentLogFollower) {
        try files.append(SessionFiles.launched("a"), to: files.transcript)
        try files.append(
            SessionFiles.subagentReads("One.swift", at: began),
            SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 60)),
            to: files.subagentLog("a")
        )
        try files.writeMetadata("a", finished: true, at: began + 60)
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude)
        try await waitUntil { tracker.nodes.map(\.state) == [.done] }
        try await Task.sleep(for: .milliseconds(100))
        return (tracker, follower)
    }

    @Test("A resumed subagent shows as running from the moment it is resumed until it finishes again")
    func resumedSubagent() async throws {
        let files = try SessionFiles()
        let began = Date(timeIntervalSinceNow: -600)
        let (tracker, follower) = try await followFinishedSubagent(in: files, began: began)
        defer { follower.stop() }

        let resumed = began + 300
        try files.writeMetadata("a", finished: false, at: resumed)
        try await waitUntil { tracker.nodes.map(\.state) == [.running] }

        try files.append(SessionFiles.subagentReads("Two.swift", at: resumed + 10), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.first?.activity == "Read Two.swift" }
        #expect(tracker.nodes.map(\.state) == [.running])

        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(resumed + 20)), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.map(\.state) == [.done] }
        try files.writeMetadata("a", finished: true, at: resumed + 20)
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.nodes.map(\.state) == [.done])
    }

    @Test("A subagent told to go on right after its turn ended is running, though only its log shows it")
    func continuedSubagent() async throws {
        let files = try SessionFiles()
        let began = Date(timeIntervalSinceNow: -600)
        let (tracker, follower) = try await followFinishedSubagent(in: files, began: began)
        defer { follower.stop() }

        try files.append(SessionFiles.subagentIsTold("Go on", at: began + 61), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.map(\.state) == [.running] }
        try files.append(SessionFiles.subagentReads("Two.swift", at: began + 65), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.first?.activity == "Read Two.swift" }

        // Stopping it leaves a message too, but not one that starts a run.
        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 70)), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.map(\.state) == [.done] }
        try files.append(SessionFiles.subagentIsTold("[Request interrupted by user]", at: began + 71), to: files.subagentLog("a"))
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.nodes.map(\.state) == [.done])
    }

    @Test("Reading a resumed subagent's log from the top does not finish it a second time")
    func resumedSubagentIsReplayed() async throws {
        let files = try SessionFiles()
        let began = Date(timeIntervalSinceNow: -600)
        try files.append(SessionFiles.launched("a"), to: files.transcript)
        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 60)), to: files.subagentLog("a"))
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker, maxSubagentLogs: 1)
        defer { follower.stop() }
        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude)
        func state(of id: String) -> SubagentState? { tracker.nodes.first { $0.id == id }?.state }
        func followed() -> [String] { follower.followedSubagentLogPaths.map { ($0 as NSString).lastPathComponent } }
        try await waitUntil { state(of: "a") == .done }

        // The only place goes to another subagent, so the first is resumed unseen by its log.
        try files.append(SessionFiles.launched("b"), to: files.transcript)
        try await waitUntil { followed() == ["agent-b.jsonl"] }
        try files.writeMetadata("a", finished: false, at: began + 300)
        try await waitUntil { state(of: "a") == .running }

        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 310)), to: files.subagentLog("b"))
        try await waitUntil { followed() == ["agent-a.jsonl"] }
        try await Task.sleep(for: .milliseconds(150))
        #expect(state(of: "a") == .running)

        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 320)), to: files.subagentLog("a"))
        try await waitUntil { state(of: "a") == .done }
    }

    @Test("A subagent resumed before the agent is handed the notice about its last run keeps running")
    func noticeHandedOverLate() async throws {
        let files = try SessionFiles()
        let began = Date(timeIntervalSinceNow: -600)
        let (tracker, follower) = try await followFinishedSubagent(in: files, began: began)
        defer { follower.stop() }
        let first = SessionFiles.notice("a"), second = SessionFiles.notice("a", result: "second")

        // Handed over while the agent is busy, which only takes it off the queue.
        try files.append(SessionFiles.queue("enqueue", first, at: began + 61), to: files.transcript)
        try files.append(SessionFiles.subagentIsTold("Go on", at: began + 100), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.map(\.state) == [.running] }
        try files.append(SessionFiles.queue("remove", first, at: began + 110), to: files.transcript)
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.nodes.map(\.state) == [.running])

        // Handed over as a message, together with one about something else.
        try files.append(SessionFiles.queue("enqueue", second, at: began + 120), to: files.transcript)
        try await waitUntil { tracker.nodes.map(\.state) == [.done] }
        try files.append(SessionFiles.subagentIsTold("Go on", at: began + 130), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.map(\.state) == [.running] }
        try files.append(SessionFiles.delivered(second + SessionFiles.notice("b1"), at: began + 140), to: files.transcript)
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.nodes.map(\.state) == [.running])

        // A message is all there is when the notice was never queued.
        try files.append(SessionFiles.delivered(SessionFiles.notice("a", "failed"), at: began + 150), to: files.transcript)
        try await waitUntil { tracker.nodes.map(\.state) == [.failed(seen: false)] }
    }

    @Test("A background command is not a subagent, though it ends with the same kind of notice")
    func backgroundCommandNotice() throws {
        let files = try SessionFiles()
        let parser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: files.transcript.path)
        #expect(parser.parseMainTranscriptLine(SessionFiles.queue("enqueue", SessionFiles.notice("b1"), at: start)).isEmpty)
        #expect(parser.parseMainTranscriptLine(SessionFiles.delivered(SessionFiles.notice("b2"), at: start)).isEmpty)

        // The launch may be further back than was read, but a subagent also has a log.
        try files.append("{}", to: files.subagentLog("a"))
        let events = parser.parseMainTranscriptLine(SessionFiles.queue("enqueue", SessionFiles.notice("a"), at: start))
        #expect(AgentLogBatch(events, origin: .liveLog).subagentEvents.count == 1)
    }

    @Test("Following a session while a subagent is on a later run shows it running, whatever its first run came to")
    func followedDuringLaterRun() async throws {
        let files = try SessionFiles()
        let began = Date(timeIntervalSinceNow: -600)
        try files.append(
            SessionFiles.launched("a"), SessionFiles.launched("b"),
            SessionFiles.queue("enqueue", SessionFiles.notice("a"), at: began + 61),
            SessionFiles.queue("enqueue", SessionFiles.notice("b"), at: began + 61),
            to: files.transcript
        )
        for id in ["a", "b"] {
            try files.append(
                SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 60)),
                SessionFiles.subagentIsTold("Go on", at: began + 300),
                to: files.subagentLog(id)
            )
        }
        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 310)), to: files.subagentLog("b"))

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }
        func state(of id: String) -> SubagentState? { tracker.nodes.first { $0.id == id }?.state }
        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude, agentStartedAt: began - 10)
        try await waitUntil { state(of: "a") == .running }
        #expect(state(of: "b") == .done)

        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 320)), to: files.subagentLog("a"))
        try await waitUntil { state(of: "a") == .done }
    }

    @Test("A subagent cut off when the agent quit is over once the session is resumed, until it is told to go on")
    func cutOffByEarlierExit() async throws {
        let files = try SessionFiles()
        let began = Date(timeIntervalSinceNow: -600)
        let quit = began + 100
        // One was on its first run, the other on its second.
        try files.append(
            SessionFiles.launched("a"), SessionFiles.launched("b"),
            SessionFiles.queue("enqueue", SessionFiles.notice("b"), at: began + 61),
            to: files.transcript
        )
        try files.append(SessionFiles.subagentTurnEnded(at: SessionFiles.stamp(began + 60)), to: files.subagentLog("b"))
        for id in ["a", "b"] {
            try files.append(SessionFiles.subagentIsTold("Go on", at: quit - 1), to: files.subagentLog(id))
            try FileManager.default.setAttributes([.modificationDate: quit], ofItemAtPath: files.subagentLog(id).path)
        }

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }
        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude, agentStartedAt: quit + 60)
        try await waitUntil { tracker.nodes.map(\.state) == [.done, .done] }
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.nodes.map(\.state) == [.done, .done])

        try files.append(SessionFiles.subagentIsTold("Go on", at: quit + 90), to: files.subagentLog("a"))
        try await waitUntil { tracker.nodes.map(\.state) == [.running, .done] }
        try files.writeMetadata("b", finished: false, at: quit + 90)
        try await waitUntil { tracker.nodes.map(\.state) == [.running, .running] }
    }

    @Test("Files written while a subagent wraps up or is stopped do not bring it back")
    func wrappingUpIsNotResuming() async throws {
        let files = try SessionFiles()
        let began = Date(timeIntervalSinceNow: -600)
        let (tracker, follower) = try await followFinishedSubagent(in: files, began: began)
        defer { follower.stop() }

        try files.writeMetadata("a", finished: false, at: began + 61)
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.nodes.map(\.state) == [.done])

        // Finishing a second time, later, moves the point after which writing counts as resuming.
        try files.writeMetadata("a", finished: true, at: began + 100)
        try await Task.sleep(for: .milliseconds(150))
        try FileManager.default.setAttributes([.modificationDate: began + 99], ofItemAtPath: files.subagentLog("a").path)
        try files.append("{}", to: files.subagentLog("b"))
        try await waitUntil { tracker.nodes.contains { $0.id == "b" } }
        #expect(tracker.nodes.first { $0.id == "a" }?.state == .done)
    }

    @Test("Only so many subagent logs are open at once, and a finished subagent makes room for the next")
    func subagentLogLimit() async throws {
        let files = try SessionFiles()
        try files.append(SessionFiles.launched("a"), SessionFiles.launched("b"), SessionFiles.launched("c"), to: files.transcript)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker, maxSubagentLogs: 2)
        defer { follower.stop() }
        func followed() -> [String] {
            follower.followedSubagentLogPaths.map { ($0 as NSString).lastPathComponent }.sorted()
        }
        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude)
        try await waitUntil { tracker.nodes.count == 3 }
        #expect(followed() == ["agent-a.jsonl", "agent-b.jsonl"])

        follower.receive(AgentLogBatch([.subagentUpsert(.finished(id: "a"))], origin: .liveLog))
        #expect(followed() == ["agent-b.jsonl", "agent-c.jsonl"])

        follower.stop()
        #expect(followed().isEmpty)
        #expect(tracker.nodes.count == 3)
    }

    @Test("Stopping drops what was read but not delivered yet, and the same session keeps its subagents when followed again")
    func stopAndFollowAgain() async throws {
        let files = try SessionFiles()
        try files.append(SessionFiles.launched("a"), SessionFiles.prompt("first"), to: files.transcript)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }
        var prompts: [String] = []
        follower.onPrompts = { prompts += $0.map(\.text) }

        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude)
        // Blocks the main actor, so the background read finishes but cannot be delivered.
        usleep(100_000)
        follower.stop()
        try await Task.sleep(for: .milliseconds(50))
        #expect(prompts.isEmpty)
        #expect(tracker.nodes.isEmpty)

        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude)
        try await waitUntil { prompts == ["first"] && tracker.nodes.count == 1 }
        follower.stop()
        follower.follow(transcriptPath: files.transcript.path, agentKind: .claude)
        #expect(tracker.nodes.map(\.id) == ["a"])

        let other = files.directory.appendingPathComponent("other.jsonl")
        try files.append("{}", to: other)
        follower.follow(transcriptPath: other.path, agentKind: .claude)
        #expect(tracker.nodes.isEmpty)
    }

    @Test("A batch keeps live transitions in order and replays only the last outcome")
    func batchSorting() {
        let events: [LogStreamEvent] = [
            .sessionStatus(.running), .sessionTitle("Old"), .subagentMarkAllFinished(start), .sessionStatus(.idle), .sessionTitle("New"),
        ]
        let live = AgentLogBatch(events, origin: .liveLog)
        #expect(live.statuses == [.running, .idle(.completed)])
        #expect(live.title == "New")
        #expect(live.subagentEvents == [.allFinished(start)])

        let replay = AgentLogBatch(events, origin: .initialReplay)
        #expect(replay.statuses == [.idle(.replayed(completed: true))])
        let interrupted = AgentLogBatch(events + [.sessionTurnCancelled], origin: .initialReplay)
        #expect(interrupted.statuses == [.idle(.replayed(completed: false))])
    }

    // MARK: - Tracking Subagents

    @Test("Observers hear about every real change once per batch, including two records turning out to be one subagent")
    func changeNotifications() {
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        var changes = 0
        tracker.onChange = { changes += 1 }

        tracker.apply([.updated(.started(id: "call", timestamp: start)), .updated(.started(id: "b", timestamp: start))], origin: .liveLog)
        #expect(changes == 1)
        tracker.apply([.updated(.started(id: "b", timestamp: start))], origin: .liveLog)
        #expect(changes == 1)

        // Nothing but the ID changes, yet rows still showing the old one would no longer work.
        tracker.apply([.updated(SubagentUpdate(id: "agent", aliasIDs: ["call"], timestamp: start))], origin: .liveLog)
        #expect(tracker.nodes.map(\.id) == ["agent", "b"])
        #expect(changes == 2)

        #expect(tracker.finishAll())
        #expect(!tracker.finishAll())
        #expect(tracker.reset())
        #expect(changes == 2)
    }

    @Test("The tree collapses shortly after the last subagent finishes, unless one starts again or the user opened it")
    func automaticCollapse() async throws {
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0.05)
        var changes = 0
        tracker.onChange = { changes += 1 }

        tracker.apply([.updated(.finished(id: "a"))], origin: .liveLog)
        tracker.apply([.updated(.started(id: "a"))], origin: .liveLog)
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.isExpanded)

        tracker.apply([.updated(.finished(id: "a"))], origin: .liveLog)
        #expect(tracker.isExpanded)
        let beforeCollapse = changes
        try await waitUntil { !tracker.isExpanded }
        #expect(changes == beforeCollapse + 1)

        #expect(tracker.setExpanded(true))
        tracker.apply([.updated(.started(id: "a")), .updated(.finished(id: "a"))], origin: .liveLog)
        try await Task.sleep(for: .milliseconds(150))
        #expect(tracker.isExpanded)

        #expect(tracker.setExpanded(false))
        tracker.apply([.updated(.started(id: "a"))], origin: .liveLog)
        #expect(!tracker.isExpanded)
    }

    @Test("Only the oldest finished subagents are dropped")
    func pruning() {
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0, maxFinishedNodes: 2)
        tracker.apply([.updated(.started(id: "active", timestamp: start))], origin: .liveLog)
        for (offset, id) in ["third", "first", "second"].enumerated() {
            let age = [3.0, 1.0, 2.0][offset]
            tracker.apply([.updated(.finished(id: id, timestamp: start + age))], origin: .liveLog)
        }
        #expect(tracker.nodes.map(\.id) == ["active", "third", "second"])
    }

    @Test("A subagent of an old session without an end is over")
    func orphanOfOldSession() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let subDir = tempDir.appendingPathComponent("sess-old/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let mainJSONL = tempDir.appendingPathComponent("sess-old.jsonl")
        try "{}\n".write(to: mainJSONL, atomically: true, encoding: .utf8)
        // Orphan subagent file without end_turn and without meta.json
        let orphanChild = subDir.appendingPathComponent("agent-orphan99.jsonl")
        try "{}\n".write(to: orphanChild, atomically: true, encoding: .utf8)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }
        follower.follow(transcriptPath: mainJSONL.path, agentKind: .claude)

        for _ in 0 ..< 60 {
            if !tracker.nodes.isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let orphan = try #require(tracker.nodes.first { $0.id == "orphan99" })
        #expect(orphan.state == .done)
    }

    @Test("Following another session forgets the subagents of the last")
    func subagentsOfAnotherSession() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logA = tempDir.appendingPathComponent("sess-A.jsonl")
        let logB = tempDir.appendingPathComponent("sess-B.jsonl")
        try (#"{"type":"assistant","timestamp":"2026-12-28T13:00:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_A","name":"Agent","input":{"subagent_type":"OldAgent","description":"From session A","run_in_background":true}}]}}"# + "\n")
            .write(to: logA, atomically: true, encoding: .utf8)
        try (#"{"type":"assistant","timestamp":"2026-12-28T13:05:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_B","name":"Agent","input":{"subagent_type":"NewAgent","description":"From session B","run_in_background":true}}]}}"# + "\n")
            .write(to: logB, atomically: true, encoding: .utf8)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let follower = AgentLogFollower(subagents: tracker)
        defer { follower.stop() }

        follower.follow(transcriptPath: logA.path, agentKind: .claude)
        for _ in 0 ..< 50 {
            if tracker.nodes.contains(where: { $0.id == "toolu_A" }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(tracker.nodes.map(\.id) == ["toolu_A"])

        // Switching to session B must clear session A's subagents cleanly!
        follower.follow(transcriptPath: logB.path, agentKind: .claude)
        for _ in 0 ..< 50 {
            if tracker.nodes.contains(where: { $0.id == "toolu_B" }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(tracker.nodes.map(\.id) == ["toolu_B"])
    }

    @Test("Late activity does not bring a finished subagent back")
    func lateActivity() throws {
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        tracker.apply([
            .updated(.started(id: "sub-1", name: "Researcher", activity: "Read A", timestamp: t0)),
            .updated(.finished(id: "sub-1", activity: "Done", timestamp: t0 + 10)),
            .updated(.activity(id: "sub-1", activity: "Read B (late)", timestamp: t0 + 5)),
        ], origin: .liveLog)
        let node = try #require(tracker.nodes.first { $0.id == "sub-1" })
        #expect(node.state == .done)
        #expect(node.activity == "Done")
    }

    @Test("Finished subagents stay visible briefly in the rail, then hide while preserving history, and reappear if resumed")
    func finishedSubagentsFadeOutFromRail() async throws {
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0.05, finishedRailRetentionSeconds: 0.08)

        // 1. Live completion stays visible briefly, then marks `hiddenInRail = true` while keeping `nodes` intact.
        tracker.apply([.updated(.started(id: "sub-1", name: "Worker", timestamp: start))], origin: .liveLog)
        #expect(tracker.nodes.first?.hiddenInRail == false)

        tracker.apply([.updated(.finished(id: "sub-1", timestamp: start + 5))], origin: .liveLog)
        #expect(tracker.nodes.first?.state == .done)
        #expect(tracker.nodes.first?.hiddenInRail == false)

        try await waitUntil { tracker.nodes.first?.hiddenInRail == true }
        #expect(tracker.nodes.count == 1)

        // 2. Resuming the hidden finished subagent restores it to the rail immediately.
        tracker.apply([.updated(.started(id: "sub-1", timestamp: start + 10))], origin: .liveLog)
        #expect(tracker.nodes.first?.state == .running)
        #expect(tracker.nodes.first?.hiddenInRail == false)

        // 3. Initial replay hides already-finished subagents immediately without lingering in the rail.
        tracker.apply([.updated(.finished(id: "old-sub", timestamp: start - 10))], origin: .initialReplay)
        #expect(tracker.nodes.first { $0.id == "old-sub" }?.hiddenInRail == true)

        // 4. Unseen errors stay visible until acknowledged, then fade out after the retention window.
        tracker.apply([.updated(.finished(id: "err-sub", isError: true, timestamp: start + 12))], origin: .liveLog)
        try await Task.sleep(for: .milliseconds(120))
        #expect(tracker.nodes.first { $0.id == "err-sub" }?.hiddenInRail == false)

        #expect(tracker.acknowledgeErrors() == true)
        try await waitUntil { tracker.nodes.first { $0.id == "err-sub" }?.hiddenInRail == true }
    }
}

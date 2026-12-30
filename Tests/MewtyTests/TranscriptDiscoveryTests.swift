import Foundation
import Testing
@testable import MewtyCore

@Suite("Transcript Discovery")
struct TranscriptDiscoveryTests {
    @Test("A new agent gets neither the log of another tab nor an old one")
    func logsOfOthersAreLeftAlone() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoPath = "/Users/dev/MewtyIso"
        let encoded = ClaudeLogAdapter.projectDirectoryName(for: repoPath)
        let projectDir = tempDir
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(encoded, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let oldLog = projectDir.appendingPathComponent("old-sess.jsonl")
        let activeTab1Log = projectDir.appendingPathComponent("tab1-sess.jsonl")
        try "{}\n".write(to: oldLog, atomically: true, encoding: .utf8)
        try "{}\n".write(to: activeTab1Log, atomically: true, encoding: .utf8)

        let oldDate = Date().addingTimeInterval(-3600)
        let recentDate = Date()
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldLog.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: activeTab1Log.path)

        let adapter = ClaudeLogAdapter()
        let claimed = Set([PathUtils.canonicalPath(activeTab1Log.path)])

        // Excluding Tab 1's transcript AND requiring files modified after agent launch (60s ago)
        // must return nil rather than attaching either Tab 1's transcript or the 1-hour-old session!
        let foundForFreshTab2 = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: repoPath,
                agentDirectory: tempDir,
                occupiedTranscriptPaths: claimed,
                minimumModificationDate: Date().addingTimeInterval(-60)
            )
        )
        #expect(foundForFreshTab2 == nil)

        // When Tab 2 creates its own fresh transcript, discovery binds ONLY Tab 2's transcript.
        let tab2Log = projectDir.appendingPathComponent("tab2-sess.jsonl")
        try "{}\n".write(to: tab2Log, atomically: true, encoding: .utf8)
        let foundNow = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: repoPath,
                agentDirectory: tempDir,
                occupiedTranscriptPaths: claimed,
                minimumModificationDate: Date().addingTimeInterval(-60)
            )
        )
        #expect(foundNow.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(tab2Log.path))
    }

    @Test("A resumed Claude session is found however old it is")
    func resumedClaudeSession() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let workspace = "/Users/dev/ResumeRepo"
        let thirtyDaysAgo = Date().addingTimeInterval(-60 * 60 * 24 * 30)
        let claudeProjDir = tempDir.appendingPathComponent(
            ".claude/projects/\(ClaudeLogAdapter.projectDirectoryName(for: workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: claudeProjDir, withIntermediateDirectories: true)
        let oldClaudeFile = claudeProjDir.appendingPathComponent("sess-old-99.jsonl")
        try "{}\n".write(to: oldClaudeFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: thirtyDaysAgo], ofItemAtPath: oldClaudeFile.path)

        let foundClaude = ClaudeLogAdapter().discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                sessionID: "sess-old-99",
                agentDirectory: tempDir.appendingPathComponent(".claude"),
                isResuming: true
            )
        )
        #expect(foundClaude.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(oldClaudeFile.path))
    }

    @Test("A resumed Pi session is found however old it is")
    func resumedPiSession() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let workspace = "/Users/dev/ResumeRepo"
        let thirtyDaysAgo = Date().addingTimeInterval(-60 * 60 * 24 * 30)
        let piProjDir = tempDir.appendingPathComponent(
            ".pi/agent/sessions/\(PiLogAdapter.projectDirectoryName(for: workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: piProjDir, withIntermediateDirectories: true)
        let oldPiFile = piProjDir.appendingPathComponent("2025-01-01_pi-old-42.jsonl")
        try "{}\n".write(to: oldPiFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: thirtyDaysAgo], ofItemAtPath: oldPiFile.path)

        let foundPi = PiLogAdapter().discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                sessionID: "pi-old-42",
                agentDirectory: tempDir.appendingPathComponent(".pi/agent"),
                isResuming: true
            )
        )
        #expect(foundPi.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(oldPiFile.path))
    }

    @Test("A new Agy gets no older log, even one still being written")
    func olderAgyLogInUse() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let externalLogsDir = tempDir
            .appendingPathComponent(".gemini/antigravity-cli/brain/ext-conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: externalLogsDir, withIntermediateDirectories: true)

        let workspace = "/Users/dev/MewtySharedWorkspace"
        let externalTranscript = externalLogsDir.appendingPathComponent("transcript.jsonl")
        try (#"{"type":"USER_INPUT","content":"<USER_REQUEST>Work on "# + workspace + #"</USER_REQUEST>"}"# + "\n")
            .write(to: externalTranscript, atomically: true, encoding: .utf8)

        // Simulate an external session created 1 hour ago whose mtime is right now (actively streaming).
        let oneHourAgo = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes(
            [.creationDate: oneHourAgo, .modificationDate: Date()],
            ofItemAtPath: externalTranscript.path
        )

        let adapter = AgyLogAdapter()
        let freshAgentCutoff = Date().addingTimeInterval(-3)
        let discovered = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                agentDirectory: tempDir.appendingPathComponent(".gemini/antigravity-cli"),
                minimumModificationDate: freshAgentCutoff,
                minimumCreationDate: freshAgentCutoff
            )
        )
        #expect(discovered == nil)
    }

    @Test("Pi exact resume recovers a retired file A even when B is newer, waits when A is occupied or delayed")
    func piExactResumeVsRetiredOccupiedAndDelayed() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let workspace = "/Users/dev/PiExactRepo"
        let piDir = tempDir.appendingPathComponent(
            ".pi/agent/sessions/\(PiLogAdapter.projectDirectoryName(for: workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)

        let idA = "11111111-1111-4111-8111-111111111111"
        let idB = "22222222-2222-4222-8222-222222222222"
        let fileA = piDir.appendingPathComponent("2026-01-01T10-00-00Z_\(idA).jsonl")
        let fileB = piDir.appendingPathComponent("2026-01-01T11-00-00Z_\(idB).jsonl")
        try "{}\n".write(to: fileB, atomically: true, encoding: .utf8)
        let newerDate = Date()
        try FileManager.default.setAttributes([.modificationDate: newerDate], ofItemAtPath: fileB.path)

        let adapter = PiLogAdapter()
        let agentDir = tempDir.appendingPathComponent(".pi/agent")

        // 1. A delayed appearance: B exists and is newer, A does not exist yet -> MUST wait (`nil`), never guess B.
        let whileMissing = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: idA,
            isExactSessionID: true,
            agentDirectory: agentDir,
            isResuming: true
        ))
        #expect(whileMissing == nil)

        // 2. A appears with an OLDER mtime than B, and A is in `retiredTranscriptPaths` (this tab left A -> B):
        //    explicit exact resume of A MUST recover A, NOT guess newer B.
        try "{}\n".write(to: fileA, atomically: true, encoding: .utf8)
        let olderDate = newerDate.addingTimeInterval(-600)
        try FileManager.default.setAttributes([.modificationDate: olderDate], ofItemAtPath: fileA.path)
        let canonA = PathUtils.canonicalPath(fileA.path)

        let recoveredA = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: idA,
            isExactSessionID: true,
            agentDirectory: agentDir,
            retiredTranscriptPaths: [canonA],
            isResuming: true
        ))
        #expect(recoveredA.map { PathUtils.canonicalPath($0.path) } == canonA)

        // 3. Heuristic resume without an exact ID MUST NOT guess back a retired file A -> picks B instead.
        let heuristic = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: nil,
            isExactSessionID: false,
            agentDirectory: agentDir,
            retiredTranscriptPaths: [canonA],
            isResuming: true
        ))
        #expect(heuristic.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(fileB.path))

        // 4. When A is occupied by another tab, exact resume of A MUST wait (`nil`), never guess B.
        let whileOccupied = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: idA,
            isExactSessionID: true,
            agentDirectory: agentDir,
            occupiedTranscriptPaths: [canonA],
            isResuming: true
        ))
        #expect(whileOccupied == nil)
    }

    @Test("Agy exact ID waits when missing or occupied, and currentTranscript follows same-PID /resume in parallel")
    func agyExactWaitingAndParallelSamePIDResume() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let agyHome = tempDir.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let brain = agyHome.appendingPathComponent("brain", isDirectory: true)
        let workspace = "/Users/dev/ParallelWorkspace"

        func makeConv(_ cid: String, mtime: Date) throws -> String {
            let log = brain.appendingPathComponent("\(cid)/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (#"{"type":"USER_INPUT","content":"<USER_REQUEST>Work on \#(workspace)</USER_REQUEST>"}"# + "\n")
                .write(to: log, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: log.path)
            return PathUtils.canonicalPath(log.path)
        }

        let now = Date()
        let convA = try makeConv("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", mtime: now.addingTimeInterval(-60))
        let convB = try makeConv("bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", mtime: now)
        let missingID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        let brainCanon = PathUtils.canonicalPath(brain.path)

        // Exact ID missing -> must wait (`nil`), never fall back to B.
        let adapterNoOpen = AgyLogAdapter { _ in ([], []) }
        #expect(adapterNoOpen.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: missingID,
            isExactSessionID: true,
            agentDirectory: agyHome,
            isResuming: true
        )) == nil)

        // Parallel Agy instances in same directory + same PID later /resume from A to B.
        func makeParallelAdapter(_ openByPID: [pid_t: [String]]) -> AgyLogAdapter {
            AgyLogAdapter { pid in
                let own = openByPID[pid] ?? []
                let others = openByPID.filter { $0.key != pid }.values.flatMap { $0 }
                return (own, Array(others))
            }
        }

        let initialAdapter = makeParallelAdapter([
            10: ["\(brainCanon)/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/scratch"],
            20: ["\(brainCanon)/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/scratch"],
        ])

        let ctx10 = TranscriptDiscoveryContext(workingDirectory: workspace, agentDirectory: agyHome, agentPID: 10)
        let ctx20 = TranscriptDiscoveryContext(workingDirectory: workspace, agentDirectory: agyHome, agentPID: 20)
        #expect(initialAdapter.currentTranscript(context: ctx10)
            == .at(path: convA, sessionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"))
        #expect(initialAdapter.currentTranscript(context: ctx20)
            == .at(path: convB, sessionID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"))

        // PID 20 closes convB, and PID 10 `/resume`s to convB.
        let resumedAdapter = makeParallelAdapter([
            10: ["\(brainCanon)/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/scratch"],
            20: [],
        ])
        #expect(resumedAdapter.currentTranscript(context: ctx10)
            == .at(path: convB, sessionID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"))

        // Steady-state check on an already-recorded session ID must NOT invoke the full-system
        // `otherInstancesOpenPaths` scan; switching to a different conversation DOES invoke it.
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let otherScanCounter = Counter()
        let lazyAdapter = AgyLogAdapter(
            ownOpenPaths: { pid in
                pid == 10 ? ["\(brainCanon)/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/scratch"] : []
            },
            otherInstancesOpenPaths: { _ in
                otherScanCounter.inc()
                return []
            }
        )
        let steadyCtx = TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            isExactSessionID: true,
            agentDirectory: agyHome,
            agentPID: 10
        )
        #expect(lazyAdapter.currentTranscript(context: steadyCtx)
            == .at(path: convA, sessionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"))
        #expect(otherScanCounter.count == 0)

        // When no open brain files exist on this PID, also skip scanning other instances.
        let emptyCtx = TranscriptDiscoveryContext(workingDirectory: workspace, agentDirectory: agyHome, agentPID: 99)
        #expect(lazyAdapter.currentTranscript(context: emptyCtx) == .unknown)
        #expect(otherScanCounter.count == 0)

        // Switching to a different ID (or initial discovery without matching ID) checks other instances.
        #expect(lazyAdapter.currentTranscript(context: ctx10)
            == .at(path: convA, sessionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"))
        #expect(otherScanCounter.count == 1)
    }

    @Test("Pi explicit paths and unrecognized explicit targets never fall back to a more recent project log")
    func piSessionPaths() throws {
        let cwd = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: cwd) }
        let project = cwd.appendingPathComponent("sessions/\(PiLogAdapter.projectDirectoryName(for: cwd.path))")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let a = cwd.appendingPathComponent("my session.jsonl")
        let customExt = cwd.appendingPathComponent("custom-log")
        let b = project.appendingPathComponent("newer.jsonl")
        try "{}\n".write(to: b, atomically: true, encoding: .utf8)
        func find(_ arguments: [String], occupied: Set<String> = []) -> String? {
            let parsed = AgentClassifier.parseResumeInfo(arguments: ["pi"] + arguments)
            let context = TranscriptDiscoveryContext(
                workingDirectory: cwd.path,
                sessionID: parsed.sessionID,
                sessionPath: parsed.sessionPath,
                isExactSessionID: parsed.hasExplicitSessionTarget,
                agentDirectory: cwd,
                occupiedTranscriptPaths: occupied,
                isResuming: parsed.isResuming
            )
            return PiLogAdapter().discoverLatestTranscript(context: context).map { PathUtils.canonicalPath($0.path) }
        }
        // Missing explicit path, empty explicit target, or invalid space-containing non-path target must never guess B.
        #expect(find(["--session", a.path]) == nil)
        #expect(find(["--session", "my session"]) == nil)
        #expect(find(["--session="]) == nil)
        #expect(find(["--session", ".."]) == nil)
        try "{}\n".write(to: a, atomically: true, encoding: .utf8)
        try "{}\n".write(to: customExt, atomically: true, encoding: .utf8)
        for path in [a.path, "./my session.jsonl", "my session.jsonl"] {
            #expect(find(["--session", path]) == PathUtils.canonicalPath(a.path))
            #expect(find(["--session=\(path)"], occupied: [a.path]) == nil)
        }
        #expect(find(["--session", "./custom-log"]) == PathUtils.canonicalPath(customExt.path))
    }

    @Test("pi --session with an 8-character ID prefix finds the matching log even with newer sessions, and missing ID returns nil")
    func piSessionIDPrefixFindsMatchingLogAndMissingIDReturnsNil() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let workspace = "/Users/dev/PiPrefixRepo"
        let piDir = tempDir.appendingPathComponent(".pi/agent", isDirectory: true)
        let projectDir = piDir.appendingPathComponent(
            "sessions/\(PiLogAdapter.projectDirectoryName(for: workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let targetLog = projectDir.appendingPathComponent("2026-12-30T10-00-00-000Z_a1b2c3d4-1111-2222-3333-444444444444.jsonl")
        let newerLog = projectDir.appendingPathComponent("2026-12-30T10-05-00-000Z_ffffffff-9999-8888-7777-666666666666.jsonl")
        let now = Date()
        try "{}\n".write(to: targetLog, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: targetLog.path)
        try "{}\n".write(to: newerLog, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: newerLog.path)

        let parsed = AgentClassifier.parseResumeInfo(arguments: ["pi", "--session", "a1b2c3d4"])
        #expect(parsed.isResuming == true)
        #expect(parsed.sessionID == "a1b2c3d4")

        let adapter = PiLogAdapter()
        let found = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: parsed.sessionID,
            isExactSessionID: parsed.sessionID != nil,
            agentDirectory: piDir,
            isResuming: parsed.isResuming
        ))
        #expect(found.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(targetLog.path))

        let missing = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace,
            sessionID: "deadbeef",
            isExactSessionID: true,
            agentDirectory: piDir,
            isResuming: true
        ))
        #expect(missing == nil)

        let other = projectDir.appendingPathComponent("2026-12-30T11-00-00Z_a1b2c3d4-2222.jsonl")
        try "{}\n".write(to: other, atomically: true, encoding: .utf8)
        for occupied: Set<String> in [[], [targetLog.path]] {
            let ambiguous = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
                workingDirectory: workspace, sessionID: parsed.sessionID, agentDirectory: piDir,
                occupiedTranscriptPaths: occupied, isResuming: true
            ))
            #expect(ambiguous == nil)
        }

        // Exact ID match still wins unambiguously over another session sharing it as a prefix.
        let exactLog = projectDir.appendingPathComponent("2026-12-30T12-00-00Z_a1b2c3d4.jsonl")
        try "{}\n".write(to: exactLog, atomically: true, encoding: .utf8)
        let exactMatch = adapter.discoverLatestTranscript(context: TranscriptDiscoveryContext(
            workingDirectory: workspace, sessionID: "a1b2c3d4", isExactSessionID: true,
            agentDirectory: piDir, isResuming: true
        ))
        #expect(exactMatch.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(exactLog.path))
    }
}

import Foundation
import Testing
@testable import MewtyCore

/// Covers how the transcript of a running Claude Code is found from the files it keeps about its processes.
@Suite("Claude Session Discovery")
final class ClaudeSessionDiscoveryTests {
    private let config = FileManager.default.temporaryDirectory
        .appendingPathComponent("mewty-claude-\(UUID().uuidString)", isDirectory: true)
    private let launch = Date().addingTimeInterval(-30)
    /// Two that Claude Code runs in directly, and one it was launched from through a shell.
    private let mine: pid_t = 101
    private let other: pid_t = 102
    private let npx: pid_t = 200

    deinit {
        try? FileManager.default.removeItem(at: config)
    }

    private func write(_ text: String, to path: String) throws -> String {
        let url = config.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return PathUtils.canonicalPath(url.path)
    }

    private func makeTranscript(_ sessionID: String, in directory: String = "/w") throws -> String {
        try write("{}\n", to: "projects/\(ClaudeLogAdapter.projectDirectoryName(for: directory))/\(sessionID).jsonl")
    }

    private func record(_ pid: pid_t, on sessionID: String, startedAt: Date? = nil) throws {
        let milliseconds = Int64((startedAt ?? launch.addingTimeInterval(5)).timeIntervalSince1970 * 1000)
        _ = try write(#"{"pid":\#(pid),"sessionId":"\#(sessionID)","cwd":"/w","startedAt":\#(milliseconds)}"#, to: "sessions/\(pid).json")
    }

    private func context(_ pid: pid_t?) -> TranscriptDiscoveryContext {
        TranscriptDiscoveryContext(
            workingDirectory: "/w",
            agentDirectory: config,
            agentPID: pid,
            minimumModificationDate: launch,
            minimumCreationDate: launch
        )
    }

    private var adapter: ClaudeLogAdapter {
        let (launch, running, npx) = (launch, Set([mine, other, npx, 201, 202]), npx)
        return ClaudeLogAdapter(processes: .init(
            startTime: { running.contains($0) ? launch : nil },
            children: { $0 == npx ? [201] : $0 == 201 ? [202] : [] }
        ))
    }

    private func current(_ pid: pid_t?) -> CurrentTranscript {
        let current = adapter.currentTranscript(context: context(pid))
        if case let .at(path, sessionID) = current {
            return .at(path: PathUtils.canonicalPath(path), sessionID: sessionID)
        }
        return current
    }

    private func search(_ pid: pid_t?) -> String? {
        adapter.discoverLatestTranscript(context: context(pid)).map { PathUtils.canonicalPath($0.path) }
    }

    @Test("An exact ID waits when missing while a search term may fall back to directory and time")
    func givenSessionID() throws {
        _ = try makeTranscript("another")
        func search(resuming: Bool = false, exact: Bool = true) -> String? {
            var context = context(nil)
            context.sessionID = "given"
            context.isExactSessionID = exact
            context.isResuming = resuming
            return adapter.discoverLatestTranscript(context: context).map { PathUtils.canonicalPath($0.path) }
        }
        // Exact ID must NEVER guess another log, whether starting or resuming.
        #expect(search(resuming: false, exact: true) == nil)
        #expect(search(resuming: true, exact: true) == nil)
        // A non-exact search term after `--resume` may fall back to directory + time.
        #expect(search(resuming: true, exact: false) != nil)

        let given = try makeTranscript("given")
        #expect(search(resuming: false, exact: true) == given)
        #expect(search(resuming: true, exact: true) == given)
    }

    @Test("Sessions started in one directory at once are told apart, and followed when the user moves to another")
    func simultaneousSessions() throws {
        let first = try makeTranscript("first")
        try record(mine, on: "first")
        try record(other, on: "second")
        #expect(current(mine) == .at(path: first, sessionID: "first"))
        // The other one has not been given a prompt, carries its known ID, and must not take over `first`.
        #expect(current(other) == .notWrittenYet(sessionID: "second"))

        let second = try makeTranscript("second")
        #expect(current(mine) == .at(path: first, sessionID: "first"))
        #expect(current(other) == .at(path: second, sessionID: "second"))

        let cleared = try makeTranscript("cleared")
        try record(mine, on: "cleared")
        #expect(current(mine) == .at(path: cleared, sessionID: "cleared"))
        try record(mine, on: "first")
        #expect(current(mine) == .at(path: first, sessionID: "first"))
    }

    @Test("A transcript is found wherever the session began, and also if a launcher runs Claude Code")
    func elsewhere() throws {
        let moved = try makeTranscript("moved", in: "/elsewhere/repo")
        try record(mine, on: "moved")
        #expect(current(mine) == .at(path: moved, sessionID: "moved"))

        // Repeated `.notWrittenYet` retries for a brand-new non-resumed session skip scanning
        // unrelated project folders while still finding the file once written in its own directory.
        var retryCtx = context(mine)
        retryCtx.sessionID = "moved"
        retryCtx.isExactSessionID = true
        retryCtx.isResuming = false
        #expect(adapter.currentTranscript(context: retryCtx) == .notWrittenYet(sessionID: "moved"))
        // Resumed sessions still scan across project directories.
        retryCtx.isResuming = true
        if case let .at(path, sid) = adapter.currentTranscript(context: retryCtx) {
            #expect(PathUtils.canonicalPath(path) == moved)
            #expect(sid == "moved")
        } else {
            Issue.record("Expected resumed session to be found across project directories")
        }

        let launched = try makeTranscript("launched")
        try record(202, on: "launched")
        #expect(current(npx) == .at(path: launched, sessionID: "launched"))
        #expect(current(201) == .at(path: launched, sessionID: "launched"))
        #expect(current(other) == .unknown)
    }

    @Test("SessionRecordWatcher wakes via kqueue when Claude's sessions/<pid>.json is created or atomically replaced")
    func sessionRecordWatcherDetectsChangesViaKqueue() async throws {
        final class SignalCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }

        let recordURL = config.appendingPathComponent("sessions/4242.json")
        let counter = SignalCounter()
        let watcher = SessionRecordWatcher {
            counter.inc()
        }
        defer { watcher.stop() }
        watcher.watch(path: recordURL.path)

        try await Task.sleep(for: .milliseconds(60))
        _ = try write(#"{"pid":4242,"sessionId":"s1","cwd":"/w","startedAt":1000}"#, to: "sessions/4242.json")

        for _ in 0 ..< 100 where counter.count == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterCreate = counter.count
        #expect(afterCreate >= 1)

        // Atomic replacement (as Claude performs on `/clear` or `/resume`) wakes the watcher again.
        _ = try write(#"{"pid":4242,"sessionId":"s2","cwd":"/w","startedAt":2000}"#, to: "sessions/4242.json")
        for _ in 0 ..< 100 where counter.count == afterCreate {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(counter.count > afterCreate)
    }

    @Test("Without a valid record of its own, a process gets the latest log that no other one is on")
    func search() throws {
        let latest = try makeTranscript("latest")
        #expect(current(mine) == .unknown)
        #expect(current(nil) == .unknown)
        #expect(search(mine) == latest)

        try record(other, on: "latest")
        #expect(search(mine) == nil)
        #expect(search(nil) == latest)
        // What Claude Code records about the process itself takes nothing away from it.
        try record(202, on: "latest")
        try FileManager.default.removeItem(at: config.appendingPathComponent("sessions/\(other).json"))
        #expect(search(npx) == latest)
        #expect(search(mine) == nil)
    }

    @Test("Records of processes that are gone or replaced, and broken ones, count for nothing", arguments: [
        "{", "[]", #"{"sessionId":"latest"}"#, #"{"sessionId":"../latest","startedAt":4102444800000}"#,
        #"{"sessionId":"","startedAt":4102444800000}"#, #"{"startedAt":4102444800000}"#,
    ])
    func invalidRecords(json: String) throws {
        let latest = try makeTranscript("latest")
        for pid in [mine, other] {
            _ = try write(json, to: "sessions/\(pid).json")
        }
        _ = try write("", to: "sessions/notes.json")
        // Its number went to another process since, or to none.
        try record(npx, on: "latest", startedAt: launch.addingTimeInterval(-600))
        try record(999, on: "latest")
        #expect(current(mine) == .unknown)
        #expect(current(npx) == .unknown)
        #expect(search(mine) == latest)
    }

    @Test("The kernel's process table shows a running process, its start, and its children")
    func processTable() throws {
        let table = ClaudeProcessRecords.ProcessTable.live
        let child = try run("/bin/sleep", ["30"])
        defer { child.terminate() }
        let started = try #require(table.startTime(child.processIdentifier))
        #expect(abs(started.timeIntervalSinceNow) < 20)
        #expect(table.children(getpid()).contains(child.processIdentifier))
        #expect(table.startTime(-1) == nil)
    }

    /// `set -m` gives each background job a process group of its own, as an interactive shell does.
    @Test("An agent counts if a program runs it in a terminal of its own, but not as a shell's background job", arguments: [
        ("/bin/bash", ["-c", "set -m; \"$0\" & wait"], false),
        ("/usr/bin/perl", ["-e", "unless (fork) { setpgrp(0, 0); exec @ARGV } wait"], true),
    ])
    func descendants(launcher: String, arguments: [String], isFound: Bool) async throws {
        let agent = try write("#!/bin/sh\nwhile :; do sleep 1; done\n", to: "claude")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agent)
        let parent = try run(launcher, arguments + [agent])
        defer { parent.terminate() }

        var child: pid_t?
        for _ in 0 ..< 300 where child == nil {
            try await Task.sleep(for: .milliseconds(10))
            child = ProcessInspector.childPIDs(of: parent.processIdentifier).first {
                ProcessInspector.arguments(pid: $0).contains(agent) && ProcessInspector.basicInfo(pid: $0)?.pgid == $0
            }
        }
        let agentPID = try #require(child)
        defer { kill(agentPID, SIGTERM) }
        let inspection = try #require(ProcessInspector.inspectForeground(pgidOrPID: parent.processIdentifier))
        #expect(inspection.agentPID == (isFound ? agentPID : nil))
    }

    private func run(_ path: String, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        return process
    }
}

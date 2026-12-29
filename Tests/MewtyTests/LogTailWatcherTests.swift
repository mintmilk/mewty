import Darwin
import Foundation
import os
import Testing
@testable import MewtyCore

/// Collects all open file descriptor paths currently held by this process matching `pathPrefix`
/// using macOS kernel `fcntl(fd, F_GETPATH)` (exact in-process equivalent of `lsof`).
private func openFileDescriptorPaths(matchingPrefix prefix: String) -> [String] {
    var result: [String] = []
    let maxFD: Int32 = 4096
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    for fd in 3 ..< maxFD {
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

private final class LockedCollector<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func append(_ value: T) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }

    func append(contentsOf values: [T]) {
        lock.lock()
        items.append(contentsOf: values)
        lock.unlock()
    }

    func snapshot() -> [T] {
        lock.lock()
        let copy = items
        lock.unlock()
        return copy
    }
}

@Suite("LogTailWatcher & DirectoryFileWatcher (kqueue)")
struct LogTailWatcherTests {
    @Test("Tails incremental appends, handles split partial lines, truncation, and closes fd cleanly")
    func tailsAppendsPartialLinesAndTruncation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-tail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("session.jsonl")
        try "{\"line\":1}\n".write(to: logURL, atomically: true, encoding: .utf8)

        let collector = LockedCollector<String>()
        let watcher = LogTailWatcher(path: logURL.path) { batch in
            collector.append(contentsOf: batch.lines)
        }
        watcher.start()

        for _ in 0 ..< 50 {
            if collector.snapshot().count >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(collector.snapshot() == ["{\"line\":1}"])

        // Verify the O_EVTONLY fd is currently held while watching.
        #expect(!openFileDescriptorPaths(matchingPrefix: tempDir.path).isEmpty)

        // Write a partial line without newline — should buffer until newline arrives.
        let fh = try FileHandle(forWritingTo: logURL)
        try fh.seekToEnd()
        fh.write(Data("{\"line\":".utf8))
        try fh.synchronize()
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(collector.snapshot().count == 1)

        // Finish the partial line + add line 3.
        fh.write(Data("2}\n{\"line\":3}\n".utf8))
        try fh.close()

        for _ in 0 ..< 60 {
            if collector.snapshot().count >= 3 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(collector.snapshot() == ["{\"line\":1}", "{\"line\":2}", "{\"line\":3}"])

        // Truncate & rewrite smaller file: offset must reset cleanly.
        try "{\"reset\":true}\n".write(to: logURL, atomically: false, encoding: .utf8)
        for _ in 0 ..< 60 {
            if collector.snapshot().contains("{\"reset\":true}") { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(collector.snapshot().last == "{\"reset\":true}")

        // Stop must synchronously release the kqueue O_EVTONLY fd -> 0 leaked fds.
        watcher.stop()
        #expect(openFileDescriptorPaths(matchingPrefix: tempDir.path).isEmpty)
    }

    @Test("DirectoryFileWatcher promotes from parent directory when subagents/ is created later and releases fd on stop")
    func directoryWatcherPromotesAndDetectsNewFiles() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-dirwatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let subagentsDir = tempDir
            .appendingPathComponent("session-1", isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)

        let added = LockedCollector<String>()
        let modified = LockedCollector<String>()

        let watcher = DirectoryFileWatcher(
            directoryPath: subagentsDir.path,
            fileFilter: { name in name.hasPrefix("agent-") }
        ) { change in
            added.append(contentsOf: change.addedFiles.map(\.lastPathComponent))
            modified.append(contentsOf: change.modifiedFiles.map(\.lastPathComponent))
        }
        watcher.start()

        // Wait briefly so ancestor watcher attaches to tempDir.
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(!openFileDescriptorPaths(matchingPrefix: tempDir.path).isEmpty)

        // Dynamically create `<session-1>/subagents/` and drop an agent file + meta file.
        try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
        let agentLog = subagentsDir.appendingPathComponent("agent-abc123.jsonl")
        let metaFile = subagentsDir.appendingPathComponent("agent-abc123.meta.json")
        try "{}\n".write(to: agentLog, atomically: true, encoding: .utf8)
        try #"{"agentType":"Explore","finished":false}"#.write(to: metaFile, atomically: true, encoding: .utf8)

        for _ in 0 ..< 80 {
            let names = Set(added.snapshot())
            if names.contains("agent-abc123.jsonl") && names.contains("agent-abc123.meta.json") {
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let discoveredNames = Set(added.snapshot())
        #expect(discoveredNames.contains("agent-abc123.jsonl"))
        #expect(discoveredNames.contains("agent-abc123.meta.json"))

        // Update meta file size -> detected as modified.
        try #"{"agentType":"Explore","description":"Updated","finished":true}"#
            .write(to: metaFile, atomically: true, encoding: .utf8)
        for _ in 0 ..< 80 {
            if modified.snapshot().contains("agent-abc123.meta.json") { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(modified.snapshot().contains("agent-abc123.meta.json"))

        watcher.stop()
        #expect(openFileDescriptorPaths(matchingPrefix: tempDir.path).isEmpty)
    }

    @Test("Incremental append on >10MB JSONL file parses in <2ms with exact offset advance and zero fd leaks")
    func largeFileIncrementalAppendUnder2ms() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-large-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largeURL = tempDir.appendingPathComponent("huge-session.jsonl")

        // Generate > 11 MB JSONL file (simulated busy Claude session).
        let fillerPayload = String(repeating: "x", count: 400)
        let fillerLine = #"{"type":"api-request-blob","hash":"h1","payload":""# + fillerPayload + "\"}\n"
        let fillerChunk = String(repeating: fillerLine, count: 256) // ~115 KB per chunk
        FileManager.default.createFile(atPath: largeURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: largeURL)
        let chunkData = Data(fillerChunk.utf8)
        for _ in 0 ..< 100 {
            writer.write(chunkData)
        }
        try writer.synchronize()

        let attrs = try FileManager.default.attributesOfItem(atPath: largeURL.path)
        let initialSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        #expect(initialSize > 10 * 1024 * 1024)

        let adapter = ClaudeLogAdapter()
        let parser = adapter.makeSessionParser(mainTranscriptPath: largeURL.path)
        let receivedEvents = LockedCollector<LogStreamEvent>()

        // Attach starting at EOF (`initialTailMaxBytes: 0` simulates already-attached steady state)
        // and verify single-line append latency is well below 2ms!
        let watcher = LogTailWatcher(path: largeURL.path, initialTailMaxBytes: 0) { batch in
            for line in batch.lines {
                let events = parser.parseMainTranscriptLine(line)
                receivedEvents.append(contentsOf: events)
            }
        }
        watcher.start()
        for _ in 0 ..< 50 {
            if watcher.currentOffset == initialSize { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(watcher.currentOffset == initialSize)

        let appendedLine = #"{"type":"assistant","timestamp":"2026-12-28T13:50:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_perf1","name":"Agent","input":{"subagent_type":"Explore","description":"Fast incremental parse check"}}]}}"# + "\n"
        let appendedData = Data(appendedLine.utf8)
        try writer.seekToEnd()
        writer.write(appendedData)
        try writer.close()

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            watcher.readPendingNow()
        }
        let elapsedMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15

        #expect(elapsedMs < 2.0, "Incremental append parse on >10MB file took \(elapsedMs)ms (limit 2ms)")
        #expect(watcher.currentOffset == initialSize + UInt64(appendedData.count))

        let events = receivedEvents.snapshot()
        let sawSubagent = events.contains { event in
            if case let .subagentUpsert(update) = event {
                return update.id == "toolu_perf1" && update.name == "Explore"
            }
            return false
        }
        #expect(sawSubagent)

        watcher.stop()
        #expect(openFileDescriptorPaths(matchingPrefix: tempDir.path).isEmpty)
    }

    @Test("A file created later is read")
    func fileCreatedLater() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("later.jsonl")
        let collected = OSAllocatedUnfairLock<[String]>(initialState: [])
        let watcher = LogTailWatcher(path: targetURL.path) { batch in
            collected.withLock { $0.append(contentsOf: batch.lines) }
        }
        watcher.start()
        defer { watcher.stop() }

        // Create file AFTER start() — parent kqueue monitor should attach automatically!
        try await Task.sleep(nanoseconds: 40_000_000)
        try "{\"hello\":\"delayed\"}\n".write(to: targetURL, atomically: true, encoding: .utf8)

        for _ in 0 ..< 80 {
            if collected.withLock({ $0.count }) >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let captured = collected.withLock { $0 }
        #expect(captured == ["{\"hello\":\"delayed\"}"])
    }

    @Test("Only the end of a large file created later is read")
    func largeFileCreatedLater() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("huge-later.jsonl")
        let receivedLines = OSAllocatedUnfairLock<[String]>(initialState: [])
        let watcher = LogTailWatcher(path: targetURL.path, initialTailMaxBytes: 256) { batch in
            receivedLines.withLock { $0.append(contentsOf: batch.lines) }
        }
        watcher.start()
        defer { watcher.stop() }

        try await Task.sleep(for: .milliseconds(40))
        // Write 50 lines (~2KB) at once after start -> delayed attach must cap to the last ~256 bytes!
        let payload = (1 ... 50).map { #"{"seq":\#($0),"pad":"xxxxxxxxxxxxxxxxxxxxxxxxxxxx"}"# }.joined(separator: "\n") + "\n"
        try payload.write(to: targetURL, atomically: true, encoding: .utf8)

        for _ in 0 ..< 80 {
            if receivedLines.withLock({ !$0.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let captured = receivedLines.withLock { $0 }
        #expect(!captured.isEmpty)
        #expect(captured.count < 15)
        #expect(captured.last?.contains(#""seq":50"#) == true)
    }
}

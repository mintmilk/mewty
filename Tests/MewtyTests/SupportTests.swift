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

    @Test("A full set drops what was added the longest ago")
    func recentSet() {
        var set = RecentSet<Int>(capacity: 3)
        for element in [1, 2, 3, 1, 4] {
            set.insert(element)
        }
        #expect(set.elements == [1, 3, 4])
        #expect(!set.contains(2))
    }
}

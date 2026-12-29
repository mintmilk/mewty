import Foundation
import Testing
@testable import MewtyCore

@Suite("Retry Schedule")
@MainActor
struct RetryScheduleTests {
    private func settle(_ schedule: RetrySchedule) async throws {
        for _ in 0 ..< 200 where schedule.isPending {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!schedule.isPending)
    }

    @Test("Attempts are repeated until one succeeds or none are left")
    func repeats() async throws {
        let schedule = RetrySchedule()
        var attempts: [Bool] = []
        schedule.start(delaysMs: [1, 1, 1], keepingLonger: false) { isLast in
            attempts.append(isLast)
            return false
        }
        #expect(schedule.isPending)
        try await settle(schedule)
        #expect(attempts == [false, false, true])

        attempts = []
        schedule.start(delaysMs: [0, 1, 1], keepingLonger: false) { isLast in
            attempts.append(isLast)
            return attempts.count == 2
        }
        try await settle(schedule)
        #expect(attempts == [false, false])

        schedule.start(delaysMs: [], keepingLonger: false) { _ in true }
        #expect(!schedule.isPending)
    }

    @Test("A new schedule replaces the pending one unless that is to be kept and goes on for longer")
    func replaces() async throws {
        let schedule = RetrySchedule()
        var ran: [String] = []
        func start(_ name: String, _ delay: UInt64, keepingLonger: Bool) {
            schedule.start(delaysMs: [delay], keepingLonger: keepingLonger) { _ in
                ran.append(name)
                return true
            }
        }
        start("long", 60, keepingLonger: false)
        start("ignored", 1, keepingLonger: true)
        try await settle(schedule)
        #expect(ran == ["long"])

        start("replaced", 60, keepingLonger: false)
        start("longer", 90, keepingLonger: true)
        start("short", 1, keepingLonger: false)
        try await settle(schedule)
        #expect(ran == ["long", "short"])

        start("cancelled", 1, keepingLonger: false)
        schedule.cancel()
        try await Task.sleep(for: .milliseconds(20))
        #expect(ran == ["long", "short"])

        // An attempt that starts another schedule leaves that one alone.
        schedule.start(delaysMs: [1], keepingLonger: false) { _ in
            start("next", 1, keepingLonger: false)
            return true
        }
        try await settle(schedule)
        #expect(ran == ["long", "short", "next"])
    }
}

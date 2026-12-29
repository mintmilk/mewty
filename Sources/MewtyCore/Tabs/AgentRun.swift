import Darwin
import Foundation

/// What a tab knows about one agent process, from before it is identified until it exits or is replaced.
///
/// `TerminalSession` ends a run by assigning a new value, so anything stored here cannot leak into
/// the next agent. State that outlives a run, such as retired transcripts, belongs to the session.
struct AgentRun {
    var pid: pid_t?
    var startTime: Date?
    var wasLaunchedToResume = false
    var transcriptSearch = TranscriptSearch()
    var lastLogStatusAt: ContinuousClock.Instant?
    var alerts = AlertLedger()

    private(set) var sessionID: String?
    private(set) var transcriptPath: String?
    /// The user typed `/resume`, and the transcript it switches to has not been found yet.
    private(set) var isAwaitingResumedTranscript = false

    var isResuming: Bool {
        wasLaunchedToResume || isAwaitingResumedTranscript
    }

    /// Returns whether the session ID changed.
    @discardableResult
    mutating func adoptSessionID(_ id: String?) -> Bool {
        guard let id, !id.isEmpty, id != sessionID else { return false }
        sessionID = id
        return true
    }

    mutating func attachTranscript(path: String, agentKind: AgentKind) {
        transcriptPath = path
        if sessionID == nil {
            sessionID = Self.sessionID(fromTranscriptPath: path, agentKind: agentKind)
        }
        isAwaitingResumedTranscript = false
        transcriptSearch = TranscriptSearch()
    }

    mutating func awaitResumedTranscript() {
        isAwaitingResumedTranscript = true
    }

    /// Lets go of the current conversation so the one being resumed can be found.
    mutating func detachTranscript() {
        transcriptPath = nil
        sessionID = nil
        transcriptSearch = TranscriptSearch()
    }

    private static func sessionID(fromTranscriptPath path: String, agentKind: AgentKind) -> String? {
        let url = URL(fileURLWithPath: path)
        switch agentKind {
        case .agy:
            // `.../brain/<conversation-id>/.system_generated/logs/transcript.jsonl`
            let components = url.pathComponents
            if let brainIdx = components.lastIndex(of: "brain"), brainIdx + 1 < components.count {
                let candidate = components[brainIdx + 1]
                return candidate.isEmpty ? nil : candidate
            }
            return nil
        case .claude, .codex, .pi:
            let stem = url.deletingPathExtension().lastPathComponent
            return stem.isEmpty ? nil : stem
        case .shell:
            return nil
        }
    }
}

/// Decides when looking for a run's transcript on disk is worth another attempt.
struct TranscriptSearch: Equatable {
    static let missCooldownSeconds: TimeInterval = 2.0

    /// The next attempt ignores the cooldown after a miss.
    private(set) var isForced = false
    private var lastMissAt: Date?
    private var suppressedUntil: Date?

    static var forced: TranscriptSearch {
        var search = TranscriptSearch()
        search.isForced = true
        return search
    }

    func canAttempt(at now: Date = Date()) -> Bool {
        if let suppressedUntil, now < suppressedUntil { return false }
        if isForced { return true }
        guard let lastMissAt else { return true }
        return now.timeIntervalSince(lastMissAt) >= Self.missCooldownSeconds
    }

    mutating func force() {
        isForced = true
    }

    mutating func recordMiss(at now: Date = Date()) {
        lastMissAt = now
        isForced = false
    }

    mutating func suppress(until date: Date) {
        suppressedUntil = date
        isForced = false
    }

    mutating func liftSuppression() {
        suppressedUntil = nil
    }
}

/// Remembers which alerts were raised, so none repeats and delivered banners can be withdrawn.
struct AlertLedger {
    enum Category: Equatable {
        case waitingOrAttention
        case completed
    }

    private static let repeatWindow: Duration = .milliseconds(1500)

    private var hasDeliveredBanner = false
    private var lastTabAlert: (category: Category, isBell: Bool, at: ContinuousClock.Instant)?
    private var announcedWaitingIDs: Set<String> = []
    private var announcedFailedIDs: Set<String> = []

    // MARK: - Tab alerts

    /// Returns whether a tab alert should be shown, remembering it if so.
    mutating func admitTabAlert(
        _ category: Category,
        isBell: Bool,
        at now: ContinuousClock.Instant = .now
    ) -> Bool {
        if let last = lastTabAlert, last.at.duration(to: now) < Self.repeatWindow {
            // A bell right after any alert adds nothing, and neither does a second alert of the
            // same category. A richer alert may still supersede a preceding bell.
            if isBell { return false }
            if !last.isBell && last.category == category { return false }
        }
        lastTabAlert = (category, isBell, now)
        return true
    }

    mutating func recordDelivery() {
        hasDeliveredBanner = true
    }

    /// Forgets the last tab alert and returns whether delivered banners need to be withdrawn.
    mutating func withdrawBanners() -> Bool {
        lastTabAlert = nil
        defer { hasDeliveredBanner = false }
        return hasDeliveredBanner
    }

    // MARK: - Subagent alerts

    /// Drops subagents that stopped asking for attention and returns the ones whose banner is now stale.
    mutating func settleSubagents(waiting: Set<String>, failed: Set<String>) -> Set<String> {
        let settled = announcedWaitingIDs.subtracting(waiting).union(announcedFailedIDs.subtracting(failed))
        announcedWaitingIDs.formIntersection(waiting)
        announcedFailedIDs.formIntersection(failed)
        return settled.subtracting(waiting).subtracting(failed)
    }

    mutating func markWaitingSubagentsSeen(_ ids: some Sequence<String>) {
        announcedWaitingIDs.formUnion(ids)
    }

    /// Returns whether this wait has not been announced before.
    mutating func announceWaitingSubagent(_ id: String) -> Bool {
        announcedWaitingIDs.insert(id).inserted
    }

    /// Returns whether this failure has not been announced before.
    mutating func announceFailedSubagent(_ id: String) -> Bool {
        announcedFailedIDs.insert(id).inserted
    }
}

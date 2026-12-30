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

    private(set) var sessionID: String?
    /// Comparison only. A paused identity must never influence which file discovery picks.
    var sessionIDBeforePause: String?
    var transcriptPathBeforePause: String?
    /// `true` when `sessionID` is an authoritative or explicit exact ID (so heuristic guessing
    /// must never substitute another log if the target file is missing or occupied).
    private(set) var hasExactSessionID = false
    private(set) var transcriptPath: String?
    /// The agent itself says which transcript it is on, so a move to another one can be seen.
    private(set) var isTranscriptRecorded = false
    /// The user typed `/resume`, and the transcript it switches to has not been found yet.
    private(set) var isAwaitingResumedTranscript = false
    /// Set briefly after a slash command (`/resume`, `/clear`, `/new`) so the following Enter
    /// inside an interactive session picker still checks for a conversation switch without
    /// scanning `libproc` on every ordinary chat prompt.
    var mayBeSwitchingConversation = false

    var isResuming: Bool {
        wasLaunchedToResume || isAwaitingResumedTranscript
    }

    /// Returns whether the session ID changed.
    @discardableResult
    mutating func adoptSessionID(_ id: String?, hasExplicitTarget: Bool = false) -> Bool {
        guard !isTranscriptRecorded else { return false }
        if let id, !id.isEmpty {
            let changed = (id != sessionID) || !hasExactSessionID
            sessionID = id
            hasExactSessionID = true
            return changed
        }
        if hasExplicitTarget, !hasExactSessionID {
            hasExactSessionID = true
        }
        return false
    }

    mutating func attachTranscript(
        path: String,
        agentKind: AgentKind,
        sessionID explicitID: String? = nil,
        isRecorded: Bool = false,
        isExact: Bool = false
    ) {
        transcriptPath = path
        sessionIDBeforePause = nil
        transcriptPathBeforePause = nil
        isTranscriptRecorded = isRecorded
        if let explicitID, !explicitID.isEmpty {
            sessionID = explicitID
            hasExactSessionID = true
        } else if sessionID == nil || isRecorded {
            sessionID = AgentLogAdapterRegistry.adapter(for: agentKind)?.sessionID(forMainTranscriptPath: path)
            if isRecorded || isExact {
                hasExactSessionID = (sessionID != nil)
            }
        }
        isAwaitingResumedTranscript = false
        mayBeSwitchingConversation = false
        transcriptSearch = TranscriptSearch()
    }

    /// Transitions the same process to a newly known conversation (even before its file exists).
    mutating func switchConversation(toSessionID newSessionID: String?, isRecorded: Bool) {
        transcriptPath = nil
        sessionIDBeforePause = nil
        transcriptPathBeforePause = nil
        isTranscriptRecorded = isRecorded
        sessionID = newSessionID
        hasExactSessionID = (newSessionID?.isEmpty == false)
        lastLogStatusAt = nil
        mayBeSwitchingConversation = false
        transcriptSearch = .forced
    }

    mutating func awaitResumedTranscript() {
        isAwaitingResumedTranscript = true
    }

    /// Lets go of the current conversation so another one can be found.
    mutating func detachTranscript() {
        transcriptPath = nil
        sessionIDBeforePause = nil
        transcriptPathBeforePause = nil
        isTranscriptRecorded = false
        sessionID = nil
        hasExactSessionID = false
        lastLogStatusAt = nil
        mayBeSwitchingConversation = false
        transcriptSearch = TranscriptSearch()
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

/// Remembers which alerts were raised, so none repeats and delivered banners can be withdrawn
/// per scope (main tab only, single subagent, or whole tab).
struct AlertLedger {
    enum Category: Equatable {
        case waitingOrAttention
        case completed
    }

    private static let repeatWindow: Duration = .milliseconds(1500)

    private var hasDeliveredMainBanner = false
    private var lastTabAlert: (category: Category, isBell: Bool, at: ContinuousClock.Instant)?
    private var announcedWaitingIDs: Set<String> = []
    private var announcedFailedIDs: Set<String> = []

    // MARK: - Main Tab Alerts

    /// Returns whether a main-tab alert should be shown, remembering it if so.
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

    mutating func recordMainDelivery() {
        hasDeliveredMainBanner = true
    }

    /// Forgets the last main-tab alert and returns whether a delivered main-tab banner needs
    /// to be withdrawn. Leaves subagent announcements untouched.
    mutating func withdrawMainBanner() -> Bool {
        lastTabAlert = nil
        defer { hasDeliveredMainBanner = false }
        return hasDeliveredMainBanner
    }

    /// Forgets the last main-tab alert and returns whether any banner (main or subagent) had been
    /// delivered and should be withdrawn for the whole tab.
    mutating func withdrawAllBanners() -> Bool {
        let hadAny = hasDeliveredMainBanner || !announcedWaitingIDs.isEmpty || !announcedFailedIDs.isEmpty
        lastTabAlert = nil
        hasDeliveredMainBanner = false
        return hadAny
    }

    // MARK: - Subagent Alerts

    /// Drops subagents that stopped asking for attention and returns the ones whose banner is now stale.
    mutating func settleSubagents(waiting: Set<String>, failed: Set<String>) -> Set<String> {
        let settled = announcedWaitingIDs.subtracting(waiting).union(announcedFailedIDs.subtracting(failed))
        announcedWaitingIDs.formIntersection(waiting)
        announcedFailedIDs.formIntersection(failed)
        return settled.subtracting(waiting).subtracting(failed)
    }

    /// Clears all subagent announcement bookkeeping and returns every ID whose banner should be cleared.
    mutating func clearAllSubagents() -> Set<String> {
        let all = announcedWaitingIDs.union(announcedFailedIDs)
        announcedWaitingIDs.removeAll()
        announcedFailedIDs.removeAll()
        return all
    }

    mutating func markWaitingSubagentsSeen(_ ids: some Sequence<String>) {
        announcedWaitingIDs.formUnion(ids)
    }

    mutating func markFailedSubagentsSeen(_ ids: some Sequence<String>) {
        announcedFailedIDs.formUnion(ids)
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

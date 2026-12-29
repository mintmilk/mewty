import Foundation

/// Decides when an idle-looking screen is convincing enough to end a running turn.
///
/// Agents keep their input box visible while they work, so a single reading proves little.
struct ScreenIdleConfirmation {
    static let requiredReadings = 2
    /// How long the screen must look idle, with nothing new in the log, before it overrules a log
    /// that says the turn is still going. Only matters when the log missed the end of a turn.
    static let openTurnPatience: Duration = .seconds(30)

    private var readings = 0
    private var idleSince: ContinuousClock.Instant?

    mutating func reset() {
        readings = 0
        idleSince = nil
    }

    /// Records an idle reading and returns whether the turn should now be considered over.
    mutating func confirm(
        isTurnOpenInLog: Bool,
        lastLogStatusAt: ContinuousClock.Instant?,
        at now: ContinuousClock.Instant = .now
    ) -> Bool {
        let since = idleSince ?? now
        idleSince = since
        readings += 1
        guard readings >= Self.requiredReadings else { return false }
        guard isTurnOpenInLog else { return true }
        let quietSince = lastLogStatusAt.map { max($0, since) } ?? since
        return quietSince.duration(to: now) >= Self.openTurnPatience
    }
}

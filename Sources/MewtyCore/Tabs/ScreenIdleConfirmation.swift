import Foundation

/// Decides when an idle-looking screen is convincing enough to end a running turn.
///
/// Agents keep their input box visible while they work, so a single reading proves little.
/// When the agent's session log says a turn is open, trust the log — never let an idle-looking
/// screen prematurely declare completion while the model is thinking or generating a long step.
struct ScreenIdleConfirmation {
    static let requiredReadings = 2

    private var readings = 0

    mutating func reset() {
        readings = 0
    }

    /// Records an idle reading and returns whether the turn should now be considered over.
    mutating func confirm(
        isTurnOpenInLog: Bool,
        lastLogStatusAt _: ContinuousClock.Instant? = nil,
        at _: ContinuousClock.Instant = .now
    ) -> Bool {
        if isTurnOpenInLog {
            readings = 0
            return false
        }
        readings += 1
        return readings >= Self.requiredReadings
    }
}

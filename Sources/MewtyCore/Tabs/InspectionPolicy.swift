/// When to look at the foreground process after something that may have changed it, or the log it
/// writes. Looking stops as soon as there is nothing left to find.
struct InspectionPolicy: Equatable, Sendable {
    let delaysMs: [UInt64]
    /// Leaves a pending series alone if it goes on for longer than this one would.
    let yieldsToLonger: Bool

    init(_ delaysMs: [UInt64], yieldsToLonger: Bool = false) {
        self.delaysMs = delaysMs
        self.yieldsToLonger = yieldsToLonger
    }

    // MARK: - Something has definitely changed

    /// The terminal has just opened, and its shell or agent is still starting.
    static let terminalOpened = Self([200, 700, 1500, 2800])
    /// An agent may be starting: a command was entered, or one took the place of another.
    static let agentStarting = Self([150, 500, 1200, 2500])
    /// The agent was given a prompt while its log is not known, so one is about to appear.
    static let logExpected = Self([250, 800, 1800, 3500])
    static let logDiscoveryEnabled = Self([100])
    static let commandFinished = Self([40])
    static let exitRequested = Self([200])
    /// Reads the working directory of the shell once more.
    static let agentExited = Self([80])

    // MARK: - Something may have changed

    static let progressReported = Self([80, 400], yieldsToLonger: true)
    static let titleChanged = Self([120, 600], yieldsToLonger: true)
    static let notificationReceived = Self([80], yieldsToLonger: true)
    static let directoryChanged = Self([100], yieldsToLonger: true)
    /// The agent shows signs of life, or a key was pressed.
    static let agentActive = Self([150], yieldsToLonger: true)
    /// The same for an agent that says which log it is on, and may say another one shortly.
    static let recordedLogMayChange = Self([150, 600, 2000], yieldsToLonger: true)
    /// An agent that was given its first prompt on the command line creates its log some time into
    /// the turn, when no key press or title announces it.
    static let turnWithoutLog = Self([1000, 2000, 4000, 8000, 15000], yieldsToLonger: true)
}

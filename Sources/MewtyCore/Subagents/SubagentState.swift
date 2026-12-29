import Foundation

/// Where a subagent is in its life.
public enum SubagentState: Equatable, Sendable {
    case running
    case waitingInput
    /// Ended without reporting a failure.
    case done
    /// A failure the user has seen keeps its red dot but no longer asks for attention.
    case failed(seen: Bool)

    public var isFinished: Bool {
        switch self {
        case .running, .waitingInput: false
        case .done, .failed: true
        }
    }

    public var isError: Bool {
        if case .failed = self { true } else { false }
    }

    public var hasUnseenError: Bool {
        self == .failed(seen: false)
    }

    public var needsAttention: Bool {
        self == .waitingInput || hasUnseenError
    }

    public func applying(_ change: SubagentChange) -> SubagentState {
        switch change {
        case .started:
            return .running
        case .waitingInput:
            return .waitingInput
        case .progressed:
            return isFinished ? self : .running
        case .unfinished:
            return isFinished ? .running : self
        case let .finished(isError):
            // The parent often repeats a completion without repeating that it failed.
            if self.isError { return self }
            return isError ? .failed(seen: false) : .done
        }
    }

    /// Combines two records of what turned out to be the same subagent. The later one decides
    /// whether it finished; a failure noted by either survives, and counts as seen only if every
    /// record of it was.
    static func merging(later: SubagentState, earlier: SubagentState) -> SubagentState {
        switch (later, earlier) {
        case let (.failed(laterSeen), .failed(earlierSeen)):
            return .failed(seen: laterSeen && earlierSeen)
        case (.done, .failed):
            return earlier
        default:
            return later
        }
    }
}

/// What one log record says about a subagent's life.
public enum SubagentChange: Equatable, Sendable {
    /// A new or resumed run. Reopens a subagent that had finished.
    case started
    /// Blocked on the user. Reopens a subagent that had finished.
    case waitingInput
    /// Work seen in a run already under way. Never reopens a finished subagent, because records
    /// from its log can arrive after the parent has reported the result.
    case progressed
    /// Its files do not call it finished. Reopens a finished subagent if they were written since,
    /// and says nothing new about any other.
    case unfinished
    case finished(isError: Bool)

    var isFinish: Bool {
        if case .finished = self { true } else { false }
    }
}

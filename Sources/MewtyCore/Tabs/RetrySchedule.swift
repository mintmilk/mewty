import Foundation

/// Repeats an attempt after each of a series of delays until it succeeds. Starting again replaces
/// whatever is still pending.
@MainActor
final class RetrySchedule {
    private var task: Task<Void, Never>?
    private var end: ContinuousClock.Instant?

    var isPending: Bool { task != nil }

    deinit {
        task?.cancel()
    }

    /// - Parameters:
    ///   - keepingLonger: Does nothing if what is pending goes on for longer than this would.
    ///   - attempt: Is told whether it is the last one and returns whether it succeeded.
    func start(
        delaysMs: [UInt64],
        keepingLonger: Bool,
        attempt: @escaping @MainActor (_ isLast: Bool) async -> Bool
    ) {
        guard !delaysMs.isEmpty else { return }
        let newEnd = ContinuousClock.now.advanced(by: .milliseconds(delaysMs.reduce(0, +)))
        if keepingLonger, let end, end > newEnd { return }

        cancel()
        end = newEnd
        task = Task { [weak self] in
            for (index, delay) in delaysMs.enumerated() {
                if delay > 0 {
                    try? await Task.sleep(for: .milliseconds(delay))
                }
                guard !Task.isCancelled else { return }
                let succeeded = await attempt(index == delaysMs.count - 1)
                // An attempt may itself start a new schedule, which cancels this one.
                guard !Task.isCancelled else { return }
                if succeeded { break }
            }
            self?.task = nil
            self?.end = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        end = nil
    }
}

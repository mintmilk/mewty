import Foundation

/// The session whose screen a `ScreenTurnMonitor` reads.
@MainActor
protocol ScreenTurnMonitorHost: AnyObject {
    var status: AgentStatus { get }
    /// Whether what the screen shows matters at the moment.
    var isScreenWorthReading: Bool { get }
    /// Whether an idle screen may end the turn without being confirmed first.
    var canInferTurnEnd: Bool { get }

    func inferStatusFromScreen() -> AgentStatus?
    func applyScreenStatus(_ status: AgentStatus, markUnreadWhenUnfocused: Bool)
    /// Ends the turn if the screen has been idle for long enough to outweigh everything else.
    func endTurn(ifConfirmedBy confirmation: inout ScreenIdleConfirmation)
}

/// Reads the screen every so often while a turn is under way, to notice approval prompts, which no
/// log mentions, and turns whose end went unreported.
@MainActor
final class ScreenTurnMonitor {
    private static let backoffThreshold: Duration = .seconds(180)
    private static let quickProbeAttempts = 2

    weak var host: (any ScreenTurnMonitorHost)?

    private var task: Task<Void, Never>?
    private var lastOutputAt: ContinuousClock.Instant?

    deinit {
        task?.cancel()
    }

    /// Records that the agent just printed something.
    func noteOutput() {
        lastOutputAt = .now
    }

    /// - Parameter isQuickProbe: The user just answered or interrupted, so an idle screen is
    ///   believed immediately. Replaces a monitor that is running, which otherwise carries on.
    func start(afterMs delay: UInt64, isQuickProbe: Bool) {
        guard host?.isScreenWorthReading == true, task == nil || isQuickProbe else { return }
        task?.cancel()
        task = Task { [weak self] in
            await self?.run(afterMs: delay, isQuickProbe: isQuickProbe)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func run(afterMs delay: UInt64, isQuickProbe: Bool) async {
        let backoffStart = ContinuousClock.now.advanced(by: Self.backoffThreshold)
        var isQuickProbe = isQuickProbe
        var attempts = 0
        var idleConfirmation = ScreenIdleConfirmation()
        var intervalMs: UInt64 = 1_200
        try? await Task.sleep(for: .milliseconds(delay))

        while !Task.isCancelled {
            guard let host, host.isScreenWorthReading else { return stop() }

            // Skip screen read right in the middle of an active output burst.
            if hadOutput(within: .milliseconds(350)) {
                idleConfirmation.reset()
                intervalMs = 1_200
                try? await Task.sleep(for: .milliseconds(450))
                continue
            }

            switch host.inferStatusFromScreen() {
            case .waitingInput:
                host.applyScreenStatus(.waitingInput, markUnreadWhenUnfocused: true)

            case .running:
                idleConfirmation.reset()
                isQuickProbe = false
                if host.status != .running {
                    host.applyScreenStatus(.running, markUnreadWhenUnfocused: false)
                }

            case .idle:
                if host.status == .running && !host.canInferTurnEnd {
                    isQuickProbe = false
                }
                if isQuickProbe {
                    host.applyScreenStatus(.idle, markUnreadWhenUnfocused: false)
                } else {
                    host.endTurn(ifConfirmedBy: &idleConfirmation)
                }

            case nil:
                idleConfirmation.reset()
            }

            // Leaving `.running` stops the monitor from inside the host.
            guard !Task.isCancelled else { return }

            if host.status != .running {
                attempts += 1
                guard isQuickProbe, attempts < Self.quickProbeAttempts else { return stop() }
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }

            // For long-running turns (>3 min), drop to a low-cost 8s heartbeat instead of dying
            // permanently and stranding the tab in `.running` / holding sleep prevention forever.
            if ContinuousClock.now >= backoffStart {
                intervalMs = 8_000
            } else if hadOutput(within: .seconds(5)) {
                intervalMs = 1_200
            } else {
                intervalMs = min(5_000, intervalMs * 3 / 2)
            }
            try? await Task.sleep(for: .milliseconds(intervalMs))
        }
    }

    private func hadOutput(within duration: Duration) -> Bool {
        lastOutputAt.map { $0.duration(to: .now) < duration } ?? false
    }
}

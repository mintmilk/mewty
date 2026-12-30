import Foundation

/// The session whose screen a `ScreenTurnMonitor` reads.
@MainActor
protocol ScreenTurnMonitorHost: AnyObject {
    var status: AgentStatus { get }
    /// Whether what the screen shows matters at the moment.
    var isScreenWorthReading: Bool { get }
    /// Whether an idle screen may end the turn without being confirmed first.
    var canInferTurnEnd: Bool { get }
    /// Whether the agent's last request failed, so that it is done unless its screen shows a retry.
    var hasFailedRequest: Bool { get }

    func inferStatusFromScreen() -> AgentStatus?
    func applyScreenSignal(_ signal: StatusSignal)
    /// Ends the turn if the screen has been idle for long enough to outweigh everything else.
    func endTurn(ifConfirmedBy confirmation: inout ScreenIdleConfirmation)
}

/// Inspects the terminal screen on demand to catch approval prompts (which logs do not record)
/// and, only when no authoritative log turn is open, unreported turn ends or stopped retries.
@MainActor
final class ScreenTurnMonitor {
    enum Mode: Equatable {
        /// One debounced screen read after terminal output settles, then stops completely.
        /// Used while a turn is open in the session log so approval prompts are caught once
        /// output pauses without running a periodic heartbeat during silent model thinking.
        case singleSettledCheck
        /// Periodic screen confirmation (1.2s -> 5s -> 8s), used only when no open log turn can
        /// declare turn end (tracking disabled, transcript not yet created, or retryable failure).
        case periodic
        /// Bounded 2-attempt check after user interruption (`Esc`/`Ctrl+C`) or prompt dismissal.
        case quickProbe
    }

    private static let backoffThreshold: Duration = .seconds(180)
    private static let quickProbeAttempts = 2

    weak var host: (any ScreenTurnMonitorHost)?

    private(set) var activeMode: Mode?
    private var task: Task<Void, Never>?
    private var lastOutputAt: ContinuousClock.Instant?

    var isRunning: Bool { task != nil }

    deinit {
        task?.cancel()
    }

    /// Records that the agent just printed something.
    func noteOutput() {
        lastOutputAt = .now
    }

    func start(afterMs delay: UInt64, mode: Mode) {
        guard host?.isScreenWorthReading == true else { return }
        if task != nil {
            switch (activeMode, mode) {
            case (_, .quickProbe):
                // Quick probes always take precedence over an existing monitor.
                break
            case (.singleSettledCheck, .periodic):
                // Upgrade single settled check to periodic when a retryable failure or unlogged
                // state needs ongoing confirmation.
                break
            case (.singleSettledCheck, .singleSettledCheck),
                 (.periodic, .periodic),
                 (.periodic, .singleSettledCheck),
                 (.quickProbe, _):
                return
            case (nil, _):
                break
            }
        }
        task?.cancel()
        activeMode = mode
        task = Task { [weak self] in
            await self?.run(afterMs: delay, mode: mode)
        }
    }

    func start(afterMs delay: UInt64, isQuickProbe: Bool) {
        start(afterMs: delay, mode: isQuickProbe ? .quickProbe : .periodic)
    }

    func stop() {
        task?.cancel()
        task = nil
        activeMode = nil
    }

    private func run(afterMs delay: UInt64, mode initialMode: Mode) async {
        let backoffStart = ContinuousClock.now.advanced(by: Self.backoffThreshold)
        var mode = initialMode
        var attempts = 0
        var idleConfirmation = ScreenIdleConfirmation()
        var intervalMs: UInt64 = 1_200
        try? await Task.sleep(for: .milliseconds(delay))

        while !Task.isCancelled {
            guard let host, host.isScreenWorthReading,
                  mode == .quickProbe || host.status != .waitingInput else { return stop() }

            // Skip screen read right in the middle of an active output burst.
            if hadOutput(within: .milliseconds(350)) {
                idleConfirmation.reset()
                intervalMs = 1_200
                try? await Task.sleep(for: .milliseconds(450))
                continue
            }

            if mode == .singleSettledCheck {
                if host.inferStatusFromScreen() == .waitingInput {
                    host.applyScreenSignal(.waitingInput)
                }
                return stop()
            }

            switch host.inferStatusFromScreen() {
            case .waitingInput:
                host.applyScreenSignal(.waitingInput)

            case .running:
                idleConfirmation.reset()
                if mode == .quickProbe {
                    mode = .periodic
                    activeMode = .periodic
                }
                if host.status != .running {
                    host.applyScreenSignal(.running)
                }

            case nil where !host.hasFailedRequest:
                idleConfirmation.reset()

            case .idle, nil:
                if host.status == .running && !host.canInferTurnEnd {
                    if mode == .quickProbe {
                        mode = .periodic
                        activeMode = .periodic
                    }
                }
                if mode == .quickProbe {
                    host.applyScreenSignal(.idle(.cancelled))
                } else {
                    host.endTurn(ifConfirmedBy: &idleConfirmation)
                }
            }

            // Leaving `.running` stops the monitor from inside the host.
            guard !Task.isCancelled else { return }

            if host.status != .running {
                attempts += 1
                guard mode == .quickProbe, attempts < Self.quickProbeAttempts else { return stop() }
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }

            // For long-running unlogged turns (>3 min), drop to a low-cost 8s heartbeat instead of
            // dying permanently and stranding the tab in `.running` / holding sleep prevention forever.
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

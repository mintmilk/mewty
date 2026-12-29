import Darwin
import Foundation

/// The processes of a tab for the Details panel. Reads them off the main thread, once a second at most.
@MainActor
final class ProcessTreeLoader {
    struct Target: Equatable {
        let tabID: UUID
        let foregroundPID: pid_t?
        let trackedAgentPID: pid_t?
    }

    private static let throttle: Duration = .seconds(1)

    var onLoad: (([ProcessDescriptor]) -> Void)?

    private var processes: [ProcessDescriptor] = []
    private var target: Target?
    private var lastLoadAt: ContinuousClock.Instant?
    private var task: Task<Void, Never>?

    deinit {
        task?.cancel()
    }

    /// Returns what is known by now, and calls `onLoad` later if it was time to look again.
    func processes(of next: Target, reload: Bool) -> [ProcessDescriptor] {
        if target?.tabID != next.tabID {
            processes = []
        }
        let isDue = lastLoadAt.map { $0.duration(to: .now) >= Self.throttle } ?? true
        if reload || isDue || target != next {
            target = next
            load(next)
        }
        return processes
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    private func load(_ target: Target) {
        lastLoadAt = .now
        task?.cancel()
        task = Task { [weak self] in
            let processes = await Task.detached(priority: .utility) {
                ProcessInspector.collectProcessTree(
                    foregroundPID: target.foregroundPID,
                    trackedAgentPID: target.trackedAgentPID
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.processes = processes
            self.onLoad?(processes)
        }
    }
}

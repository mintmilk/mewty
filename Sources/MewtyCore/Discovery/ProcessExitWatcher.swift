import Darwin
import Dispatch
import Foundation

/// Event-driven process exit observer backed by kernel `kqueue` (`EVFILT_PROC` / `NOTE_EXIT`).
/// Uses 0% CPU while the watched process runs and invokes `onExit` immediately upon exit.
@MainActor
public final class ProcessExitWatcher {
    public private(set) var watchedPID: pid_t?

    private var source: (any DispatchSourceProcess)?
    private var generation: UInt64 = 0

    public init() {}

    deinit {
        source?.cancel()
    }

    /// Starts watching `pid` for exit. Watching the same already-monitored PID is a no-op.
    public func watch(pid: pid_t, onExit: @escaping @MainActor (pid_t) -> Void) {
        guard pid > 1 else {
            stop()
            return
        }
        if watchedPID == pid, source != nil {
            return
        }

        stop()
        generation &+= 1
        let expectedGeneration = generation
        watchedPID = pid

        let processSource = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: .main
        )
        processSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == expectedGeneration else { return }
                let exitedPID = pid
                self.stop()
                onExit(exitedPID)
            }
        }
        source = processSource
        processSource.resume()

        // Guard against the race where `pid` already exited right before kqueue attached.
        if !ProcessInspector.isProcessAlive(pid: pid) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                let exitedPID = pid
                self.stop()
                onExit(exitedPID)
            }
        }
    }

    public func stop() {
        generation &+= 1
        watchedPID = nil
        if let active = source {
            source = nil
            active.cancel()
        }
    }
}

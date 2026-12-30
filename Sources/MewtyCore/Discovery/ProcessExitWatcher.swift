import Darwin
import Dispatch
import Foundation

/// Event-driven process exit observer backed by kernel `kqueue` (`EVFILT_PROC` / `NOTE_EXIT`).
/// Uses 0% CPU while the watched process runs and invokes `onExit` immediately upon exit.
@MainActor
public final class ProcessExitWatcher {
    public private(set) var watchedPID: pid_t?

    private var source: (any DispatchSourceProcess)?
    private var onExitHandler: (@MainActor (pid_t) -> Void)?
    private var generation: UInt64 = 0

    public init() {}

    deinit {
        source?.cancel()
    }

    /// Starts watching `pid` for exit. Re-watching the same already-monitored PID updates
    /// the callback handler without recreating the kernel `kqueue` source.
    public func watch(pid: pid_t, onExit: @escaping @MainActor (pid_t) -> Void) {
        guard pid > 1 else {
            stop()
            return
        }
        if watchedPID == pid, source != nil {
            onExitHandler = onExit
            return
        }

        stop()
        generation &+= 1
        let expectedGeneration = generation
        watchedPID = pid
        onExitHandler = onExit

        let processSource = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: .main
        )
        processSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == expectedGeneration else { return }
                let exitedPID = pid
                let handler = self.onExitHandler
                self.stop()
                handler?(exitedPID)
            }
        }
        source = processSource
        // Also delivered if the process is already gone.
        processSource.resume()
    }

    public func stop() {
        generation &+= 1
        watchedPID = nil
        onExitHandler = nil
        if let active = source {
            source = nil
            active.cancel()
        }
    }
}

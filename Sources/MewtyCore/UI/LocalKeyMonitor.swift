import AppKit

/// Sees key presses before the app does, for shortcuts that menus do not get reliably.
@MainActor
final class LocalKeyMonitor {
    private nonisolated(unsafe) var monitor: Any?

    /// - Parameter handle: Returns whether the key press was meant for it, so nobody else gets it.
    init(handle: @escaping @MainActor (NSEvent) -> Bool) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

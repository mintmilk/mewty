import AppKit
import GhosttyTerminal

/// Thin AppKit subclass of `AppTerminalView` providing an event hook on Enter/Return
/// (used by event-driven command/Agent discovery without background polling).
@MainActor
public final class WispTerminalView: AppTerminalView {
    /// Fired when the user presses Return/Enter inside this terminal surface.
    public var onSubmitReturnKey: (() -> Void)?

    public override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        super.keyDown(with: event)
        if isReturn {
            onSubmitReturnKey?()
        }
    }

    @discardableResult
    public func focusTerminal() -> Bool {
        acquireProgrammaticFocus()
    }
}

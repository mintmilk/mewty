import AppKit
import GhosttyTerminal

/// Thin AppKit subclass of `AppTerminalView` providing pre/post Enter notifications
/// and middle-click paste suppression without interfering with PTY input.
@MainActor
public final class MewtyTerminalView: AppTerminalView {
    /// Fired immediately before Return/Enter is forwarded to the PTY (while the typed
    /// input line is still visible on screen).
    public var onWillSubmitReturnKey: (() -> Void)?

    /// Fired immediately after Return/Enter is forwarded to the PTY.
    public var onSubmitReturnKey: (() -> Void)?

    /// Fired after a non-Return keyDown event is forwarded to the PTY (used for
    /// clearing unread alerts and zero-hook agent turn monitoring).
    public var onPostKeyDown: ((NSEvent) -> Void)?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        if let metal = layer as? CAMetalLayer {
            // Double-buffering saves ~10MB IOSurface memory per surface vs macOS's 3-drawable default.
            metal.maximumDrawableCount = 2
        }
    }

    public override func keyDown(with event: NSEvent) {
        let isReturnKey = KeyCode.isReturn(event.keyCode)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isPlainReturn = isReturnKey && modifiers.isDisjoint(with: [.shift, .command, .option, .control])
        // Never treat IME composition confirmation (e.g. Pinyin / Kana preedit Return) as a PTY submit.
        let isSubmittingReturn = isPlainReturn && !hasMarkedText()

        if isSubmittingReturn {
            onWillSubmitReturnKey?()
        }
        super.keyDown(with: event)
        if isSubmittingReturn {
            onSubmitReturnKey?()
        } else {
            onPostKeyDown?(event)
        }
    }

    public override func otherMouseDown(with event: NSEvent) {
        // Middle-click paste is disabled in Mewty. Avoid forwarding to AppTerminalView,
        // which unconditionally maps all otherMouse* buttons to GHOSTTY_MOUSE_MIDDLE.
        guard event.buttonNumber != 2 else { return }
        nextResponder?.otherMouseDown(with: event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber != 2 else { return }
        nextResponder?.otherMouseDragged(with: event)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber != 2 else { return }
        nextResponder?.otherMouseUp(with: event)
    }

    @discardableResult
    public func focusTerminal() -> Bool {
        acquireProgrammaticFocus()
    }
}

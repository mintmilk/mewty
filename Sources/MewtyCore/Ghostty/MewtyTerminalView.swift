import AppKit
import GhosttyTerminal

/// Thin AppKit subclass of `AppTerminalView` providing pre/post Enter hooks,
/// cursor-geometry access, and shell autocomplete interception without polling.
///
/// NOTE: `AppTerminalView` replaces `self.layer` with a `CAMetalLayer`, so we NEVER add
/// subviews directly to `MewtyTerminalView`. Instead, `inlineSuggestionOverlay` is mounted
/// by `TerminalStageView` inside a sibling non-Metal overlay host strictly above Metal.
@MainActor
public final class MewtyTerminalView: AppTerminalView {
    /// Fired immediately before Return/Enter is forwarded to the PTY (while the typed
    /// input line is still visible on screen).
    public var onWillSubmitReturnKey: (() -> Void)?

    /// Fired immediately after Return/Enter is forwarded to the PTY.
    public var onSubmitReturnKey: (() -> Void)?

    /// Optional pre-keyDown interceptor (used for accepting inline suggestions,
    /// Tab path resolution, and navigating the Candidate Panel). Return `true` to consume.
    public var onInterceptKeyDown: ((NSEvent) -> Bool)?

    /// Fired after a keyDown event is forwarded to the PTY (used to schedule a single
    /// debounced autocomplete refresh).
    public var onPostKeyDown: ((NSEvent) -> Void)?

    /// Fired on mouse clicks, scroll wheel gestures, or focus loss so stale inline ghost
    /// text is dismissed immediately.
    public var onShouldClearAutocomplete: (() -> Void)?

    public let inlineSuggestionOverlay = InlineSuggestionOverlayView(frame: .zero)

    public override init(frame: NSRect) {
        super.init(frame: frame)
        if let metal = layer as? CAMetalLayer {
            // Double-buffering saves ~10MB IOSurface memory per surface vs macOS's 3-drawable default.
            metal.maximumDrawableCount = 2
        }
    }

    public override func keyDown(with event: NSEvent) {
        if onInterceptKeyDown?(event) == true {
            return
        }

        let isReturnKey = event.keyCode == 36 || event.keyCode == 76
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isPlainReturn = isReturnKey && modifiers.isDisjoint(with: [.shift, .command, .option, .control])

        if isPlainReturn {
            onWillSubmitReturnKey?()
        }
        super.keyDown(with: event)
        if isPlainReturn {
            onSubmitReturnKey?()
        } else {
            onPostKeyDown?(event)
        }
    }

    public override func mouseDown(with event: NSEvent) {
        onShouldClearAutocomplete?()
        super.mouseDown(with: event)
    }

    public override func scrollWheel(with event: NSEvent) {
        onShouldClearAutocomplete?()
        super.scrollWheel(with: event)
    }

    public override func resignFirstResponder() -> Bool {
        onShouldClearAutocomplete?()
        return super.resignFirstResponder()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        if frame.size != newSize {
            onShouldClearAutocomplete?()
        }
        super.setFrameSize(newSize)
    }

    /// Returns the terminal cursor's current screen-space rectangle via Ghostty's IME rect.
    public func cursorScreenRect() -> NSRect {
        firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
    }

    /// Returns exact cursor cell geometry (cell rect in overlay coordinates + Ghostty's exact
    /// sub-pixel text baseline offset above the cell bottom) queried directly from `surface`.
    public func cursorCellGeometry(surface: TerminalSurface?) -> CursorCellGeometry {
        let screenRect = cursorScreenRect()
        guard let window, screenRect != .zero else {
            return CursorCellGeometry(overlayRect: .zero, baselineFromCellBottom: nil)
        }
        let windowRect = window.convertFromScreen(screenRect)
        let localRect = convert(windowRect, from: nil)
        let targetView = inlineSuggestionOverlay.superview ?? self
        var overlayRect = targetView.convert(windowRect, from: nil)

        var exactBaselineFromCellBottom: CGFloat?
        var resolvedCursorColumn: Int?

        if let surface,
           let c0 = surface.readCells(0 ... 0, columns: 2, viewport: true),
           c0.firstBaseline.x >= 0, c0.firstBaseline.y >= 0
        {
            var cellWidth = localRect.width
            if let c1 = surface.readCells(1 ... 1, columns: 2, viewport: true),
               c1.firstBaseline.x > c0.firstBaseline.x
            {
                let measuredCellW = c1.firstBaseline.x - c0.firstBaseline.x
                if measuredCellW > 3 && measuredCellW < 40 {
                    cellWidth = measuredCellW
                    overlayRect.size.width = measuredCellW
                }
            }

            // Ghostty's `ghostty_surface_ime_point` reports X at the horizontal center of the
            // cursor cell (`col * cellWidth + cellWidth / 2`) for macOS IME popups. Snap back
            // to the exact column cell left edge using Ghostty's live `firstBaseline.x` grid.
            if cellWidth > 3 {
                let col = max(0, floor((localRect.minX - c0.firstBaseline.x + 0.001) / cellWidth))
                resolvedCursorColumn = Int(col)
                let exactLocalX = c0.firstBaseline.x + col * cellWidth
                let deltaX = exactLocalX - localRect.minX
                overlayRect.origin.x += deltaX
            }

            var cellHeight = localRect.height
            if let r1 = surface.readCells(2 ... 2, columns: 2, viewport: true),
               r1.firstBaseline.y > c0.firstBaseline.y
            {
                let measuredCellH = r1.firstBaseline.y - c0.firstBaseline.y
                if measuredCellH > 6 && measuredCellH < 80 {
                    cellHeight = measuredCellH
                    overlayRect.size.height = measuredCellH
                }
            }

            if cellHeight > 4 {
                let imeBottomFromTop = bounds.height - localRect.minY
                let delta = imeBottomFromTop - c0.firstBaseline.y
                let baseline = delta - floor((delta + 0.0001) / cellHeight) * cellHeight
                if baseline >= 0 && baseline < cellHeight {
                    exactBaselineFromCellBottom = baseline
                }
            }
        }

        return CursorCellGeometry(
            overlayRect: overlayRect,
            baselineFromCellBottom: exactBaselineFromCellBottom,
            cursorColumn: resolvedCursorColumn
        )
    }

    @discardableResult
    public func focusTerminal() -> Bool {
        acquireProgrammaticFocus()
    }
}

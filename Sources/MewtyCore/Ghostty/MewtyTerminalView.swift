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
    private enum CellGeometryBounds {
        static let minCellWidth: CGFloat = 3
        static let maxCellWidth: CGFloat = 40
        static let minCellHeight: CGFloat = 6
        static let maxCellHeight: CGFloat = 80
        static let minBaselineCellHeight: CGFloat = 4
        static let sameAxisTolerance: CGFloat = 0.5
        static let snapEpsilon: CGFloat = 0.001
        static let baselineFloorEpsilon: CGFloat = 0.0001
    }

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

    public override func mouseDown(with event: NSEvent) {
        onShouldClearAutocomplete?()
        super.mouseDown(with: event)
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

    /// Returns exact cursor cell geometry (cell rect in `coordinateView` coordinates + Ghostty's
    /// exact sub-pixel text baseline offset above the cell bottom) queried directly from `surface`.
    ///
    /// Pass `coordinateView` explicitly (e.g. the sibling overlay host view) rather than coupling
    /// through `inlineSuggestionOverlay.superview`. When `nil`, falls back to
    /// `inlineSuggestionOverlay.superview ?? self`.
    public func cursorCellGeometry(
        surface: TerminalSurface?,
        in coordinateView: NSView? = nil
    ) -> CursorCellGeometry {
        let screenRect = cursorScreenRect()
        guard let window,
              screenRect != .zero,
              bounds.width >= CellGeometryBounds.minCellWidth,
              bounds.height >= CellGeometryBounds.minCellHeight
        else {
            return CursorCellGeometry(overlayRect: .zero, baselineFromCellBottom: nil)
        }

        let windowRect = window.convertFromScreen(screenRect)
        let localRect = convert(windowRect, from: nil)
        guard localRect.minX.isFinite,
              localRect.minY.isFinite,
              localRect.width.isFinite,
              localRect.height.isFinite
        else {
            return CursorCellGeometry(overlayRect: .zero, baselineFromCellBottom: nil)
        }

        let targetView = coordinateView ?? inlineSuggestionOverlay.superview ?? self
        var overlayRect = targetView.convert(windowRect, from: nil)

        var exactBaselineFromCellBottom: CGFloat?
        var resolvedCursorColumn: Int?

        if let surface,
           let c0 = surface.readCells(0 ... 0, columns: 2, viewport: true),
           c0.firstBaseline.x.isFinite, c0.firstBaseline.y.isFinite,
           c0.firstBaseline.x >= 0, c0.firstBaseline.y >= 0
        {
            var cellWidth = localRect.width
            // Guard against 1-column terminals: require at least two columns of view width
            // and verify the probed cell (1, 0) lies on the exact same row to the right of (0, 0).
            if bounds.width >= CellGeometryBounds.minCellWidth * 2,
               let c1 = surface.readCells(1 ... 1, columns: 2, viewport: true),
               c1.firstBaseline.x.isFinite, c1.firstBaseline.y.isFinite,
               c1.firstBaseline.x > c0.firstBaseline.x,
               c1.firstBaseline.y >= 0,
               abs(c1.firstBaseline.y - c0.firstBaseline.y) <= CellGeometryBounds.sameAxisTolerance
            {
                let measuredCellW = c1.firstBaseline.x - c0.firstBaseline.x
                if measuredCellW > CellGeometryBounds.minCellWidth
                    && measuredCellW < CellGeometryBounds.maxCellWidth
                {
                    cellWidth = measuredCellW
                    overlayRect.size.width = measuredCellW
                }
            }

            // Ghostty's `ghostty_surface_ime_point` reports X at the horizontal center of the
            // cursor cell (`col * cellWidth + cellWidth / 2`) for macOS IME popups. Snap back
            // to the exact column cell left edge using Ghostty's live `firstBaseline.x` grid.
            if cellWidth > CellGeometryBounds.minCellWidth {
                let col = max(
                    0,
                    floor((localRect.minX - c0.firstBaseline.x + CellGeometryBounds.snapEpsilon) / cellWidth)
                )
                resolvedCursorColumn = Int(col)
                let exactLocalX = c0.firstBaseline.x + col * cellWidth
                let deltaX = exactLocalX - localRect.minX
                overlayRect.origin.x += deltaX
            }

            var cellHeight = localRect.height
            // Guard against 1-row terminals: require at least two rows of view height
            // and verify the probed cell (0, 1) shares the same column directly below (0, 0).
            if bounds.height >= CellGeometryBounds.minCellHeight * 2,
               let r1 = surface.readCells(2 ... 2, columns: 2, viewport: true),
               r1.firstBaseline.x.isFinite, r1.firstBaseline.y.isFinite,
               r1.firstBaseline.x >= 0,
               r1.firstBaseline.y > c0.firstBaseline.y,
               abs(r1.firstBaseline.x - c0.firstBaseline.x) <= CellGeometryBounds.sameAxisTolerance
            {
                let measuredCellH = r1.firstBaseline.y - c0.firstBaseline.y
                if measuredCellH > CellGeometryBounds.minCellHeight
                    && measuredCellH < CellGeometryBounds.maxCellHeight
                {
                    cellHeight = measuredCellH
                    overlayRect.size.height = measuredCellH
                }
            }

            if cellHeight > CellGeometryBounds.minBaselineCellHeight {
                let imeBottomFromTop = bounds.height - localRect.minY
                let delta = imeBottomFromTop - c0.firstBaseline.y
                let baseline = delta - floor((delta + CellGeometryBounds.baselineFloorEpsilon) / cellHeight) * cellHeight
                if baseline.isFinite, baseline >= 0, baseline < cellHeight {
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

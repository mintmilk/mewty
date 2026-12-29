import AppKit

/// Knows whether the pointer is over a view whose buttons only show then.
/// The view passes on `updateTrackingAreas()` and tells when it disappears.
@MainActor
final class HoverReveal: NSResponder {
    private(set) var isHovered = false
    var onChange: ((_ animated: Bool) -> Void)?

    private var trackingArea: NSTrackingArea?

    func updateTrackingArea(of view: NSView) {
        removeTrackingArea(from: view)
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, !view.bounds.isEmpty else {
            setHovered(false, animated: false)
            return
        }
        let isInside = Self.isPointerInside(view)
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if isInside {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(rect: view.bounds, options: options, owner: self, userInfo: nil)
        view.addTrackingArea(area)
        trackingArea = area
        setHovered(isInside, animated: false)
    }

    func removeTrackingArea(from view: NSView) {
        if let trackingArea {
            view.removeTrackingArea(trackingArea)
        }
        trackingArea = nil
    }

    func syncWithPointer(over view: NSView) {
        setHovered(Self.isPointerInside(view), animated: false)
    }

    func reset() {
        setHovered(false, animated: false)
    }

    override func mouseEntered(with _: NSEvent) {
        setHovered(true, animated: true)
    }

    override func mouseExited(with _: NSEvent) {
        setHovered(false, animated: true)
    }

    private func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        onChange?(animated)
    }

    private static func isPointerInside(_ view: NSView) -> Bool {
        guard let window = view.window, !view.isHiddenOrHasHiddenAncestor else { return false }
        let point = view.convert(HoverTrackingView.cursorState(window).pointInWindow, from: nil)
        return view.bounds.intersection(view.visibleRect).contains(point)
    }
}

extension NSView {
    func setRevealed(_ isRevealed: Bool, animated: Bool) {
        let alpha: CGFloat = isRevealed ? 1 : 0
        guard animated else {
            alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionTokens.hoverRevealDuration
            animator().alphaValue = alpha
        }
    }
}

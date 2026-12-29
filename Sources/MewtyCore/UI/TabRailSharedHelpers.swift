import AppKit
import Foundation

/// Shared menu builder for 9-color vertical bar submenus (Tab Tag, Group Color, Layer Color),
/// eliminating duplicate menu construction across `TabRowView` and `TabGroupHeaderView`.
@MainActor
enum TabTagMenuBuilder {
    static func makeColorSubmenu(
        title: String,
        selectedColor: TabTagColor?,
        isDark: Bool,
        target: AnyObject,
        action: Selector,
        representedObject: (TabTagColor) -> Any
    ) -> NSMenu {
        let menu = NSMenu(title: title)
        for color in TabTagColor.allCases {
            let item = NSMenuItem(
                title: color.displayName,
                action: action,
                keyEquivalent: ""
            )
            item.target = target
            item.representedObject = representedObject(color)
            item.image = TabTagSwatchRenderer.verticalBarImage(color: color.color(isDark: isDark))
            item.state = (selectedColor == color) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
}

/// Shared IME-safe Return / Escape command handler for inline rename text fields in
/// `TabRowView` and `TabGroupHeaderView`.
@MainActor
enum InlineRenameCommandHandler {
    static func handle(
        textView: NSTextView,
        commandSelector: Selector,
        onCommit: () -> Void,
        onCancel: () -> Void
    ) -> Bool {
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onCommit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel()
            return true
        }
        return false
    }
}

/// Shared `NSTrackingArea` reinstall & window-detach helper used by hover-revealing chrome
/// containers (`StageHeaderView`, `DetailsPanelView`, `TabRailView`).
@MainActor
extension NSView {
    func reinstallHoverTrackingArea(
        existing: inout NSTrackingArea?,
        useVisibleRectIntersection: Bool = false
    ) -> Bool {
        if let previous = existing {
            removeTrackingArea(previous)
            existing = nil
        }

        let inside = isCursorInsideHoverBounds(useVisibleRectIntersection: useVisibleRectIntersection)

        guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else {
            return false
        }

        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .activeAlways,
            .inVisibleRect,
        ]
        if inside {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        existing = area
        return inside
    }

    func removeHoverTrackingArea(_ existing: inout NSTrackingArea?) {
        if let area = existing {
            removeTrackingArea(area)
            existing = nil
        }
    }

    func isCursorInsideHoverBounds(useVisibleRectIntersection: Bool = false) -> Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else {
            return false
        }
        let targetRect: NSRect
        if useVisibleRectIntersection {
            let activeRect = bounds.intersection(visibleRect)
            guard !activeRect.isNull, !activeRect.isEmpty else { return false }
            targetRect = activeRect
        } else {
            targetRect = bounds
        }
        let windowPoint = HoverTrackingView.cursorOverrideForTesting(in: window)?.pointInWindow
            ?? window.mouseLocationOutsideOfEventStream
        let point = convert(windowPoint, from: nil)
        return targetRect.contains(point)
    }
}

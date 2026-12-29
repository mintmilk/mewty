import AppKit
import Foundation

/// Single typed action channel flowing upward from sidebar rows (`TabGroupHeaderView`, `TabRowView`,
/// `SubagentRowView`) through `TabRailView` to `MainWindowController`, replacing dozens of per-action closures.
public enum TabRailAction: Equatable, Sendable {
    case selectTab(UUID)
    case selectSubagent(tabID: UUID, subagentID: String)
    case createTab(TabLaunchProfile)
    case closeTab(UUID)
    case toggleSubagentTree(UUID)
    case renameTab(id: UUID, title: String?)
    case copyWorkingDirectory(UUID)
    case createGroup(tabID: UUID)
    case moveTabToGroup(tabID: UUID, groupID: UUID)
    case removeTabFromGroup(UUID)
    case toggleGroupCollapsed(UUID)
    case renameGroup(id: UUID, name: String)
    case setGroupColor(id: UUID, color: TabGroupColor)
    case ungroup(UUID)
    case hideSidebar
    case finishInlineRename
}

/// Shared IME-safe Return / Escape command handler for inline rename text fields.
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

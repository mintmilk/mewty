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
    /// Moves a tab to a top-level (ungrouped) slot or into a specific member slot of a group.
    case moveTab(id: UUID, to: TabDropTarget)
    /// Moves a group among the top-level groups and ungrouped tabs.
    case moveGroup(id: UUID, to: Int)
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

enum RailReorderEvent {
    case moved(NSPoint)
    case released(NSPoint)
    case cancelled
}

/// Shared vertical drag-to-reorder gesture state for sidebar rows (`TabRowView`, `TabGroupHeaderView`):
/// distinguishes a normal click (`< 4pt` vertical travel) from a reorder drag, guards against
/// interrupted presses, autoscrolls the enclosing scroll view, and cancels cleanly on press end.
@MainActor
final class RailReorderDrag {
    static let threshold: CGFloat = 4

    private var dragStart: NSPoint?
    private var isReordering = false

    func begin(at pointInWindow: NSPoint, isTrackingPress: Bool) {
        isReordering = false
        dragStart = isTrackingPress ? pointInWindow : nil
    }

    /// Returns `true` when the drag event has been handled by reordering (caller skips `super.mouseDragged`).
    func handleDragged(
        with event: NSEvent,
        in view: HoverTrackingView,
        onReorder: (RailReorderEvent) -> Void
    ) -> Bool {
        guard let dragStart else { return true }
        if !isReordering {
            guard abs(event.locationInWindow.y - dragStart.y) >= Self.threshold else {
                return false
            }
            // A press that was interrupted, such as by another window, does not become a drag.
            guard view.isTrackingPress else { return true }
            isReordering = true
        }
        view.autoscroll(with: event)
        onReorder(.moved(event.locationInWindow))
        return true
    }

    /// Returns `true` when releasing finished a reorder drag (caller skips `super.mouseUp`).
    func handleMouseUp(
        with event: NSEvent,
        in view: HoverTrackingView,
        onReorder: (RailReorderEvent) -> Void
    ) -> Bool {
        dragStart = nil
        guard isReordering else { return false }
        isReordering = false
        view.setPressedState(false)
        onReorder(.released(event.locationInWindow))
        return true
    }

    func handleDidEndPressTracking(onReorder: (RailReorderEvent) -> Void) {
        dragStart = nil
        guard isReordering else { return }
        isReordering = false
        onReorder(.cancelled)
    }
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

/// Reusable inline-rename controller shared by `TabRowView` and `TabGroupHeaderView`:
/// manages container & field styling, CJK/IME composition safety (`hasMarkedText()`),
/// Return commit, Escape cancel, focus-loss commit, superview-detach cancel, and focus return.
@MainActor
final class InlineRenameController: NSObject, NSTextFieldDelegate {
    let containerView = NSView()
    let textField = NSTextField()

    private(set) var isEditing = false

    var onWillBegin: (() -> Void)?
    var onDidEnd: ((_ commit: Bool, _ rawText: String, _ restoreTerminalFocus: Bool) -> Void)?

    init(font: NSFont, accessibilityPrefix: String) {
        super.init()

        containerView.wantsLayer = true
        containerView.layer?.cornerRadius = UIRadius.xs
        containerView.layer?.borderWidth = 1
        containerView.isHidden = true
        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.setAccessibilityIdentifier("\(accessibilityPrefix).renameContainer")

        textField.font = font
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byClipping
        textField.cell?.isScrollable = true
        textField.delegate = self
        textField.isHidden = true
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.setAccessibilityIdentifier("\(accessibilityPrefix).renameField")
        containerView.addSubview(textField)

        NSLayoutConstraint.activate([
            textField.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 5),
            textField.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -5),
            textField.centerYAnchor.constraint(equalTo: containerView.centerYAnchor),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        textField.textColor = theme.foreground.nsColor
        containerView.layer?.backgroundColor = MewtyColor.black.withAlpha(0.32).cgColor
        containerView.layer?.borderColor = theme.accent.withAlpha(0.85).cgColor
    }

    func begin(initialText: String, in hostView: NSView) {
        guard !isEditing else { return }
        isEditing = true
        textField.stringValue = initialText
        containerView.isHidden = false
        textField.isHidden = false
        onWillBegin?()
        hostView.layoutSubtreeIfNeeded()

        if let window = hostView.window {
            window.makeFirstResponder(textField)
            textField.currentEditor()?.selectAll(nil)
        }
    }

    func finish(
        commit: Bool,
        restoreTerminalFocus: Bool = false,
        resignFirstResponder: Bool = true,
        in hostView: NSView
    ) {
        guard isEditing else { return }
        isEditing = false

        let rawText = textField.stringValue
        containerView.isHidden = true
        textField.isHidden = true

        if resignFirstResponder,
           let window = hostView.window,
           window.firstResponder === textField.currentEditor() || window.firstResponder === textField
        {
            window.makeFirstResponder(nil)
        }

        onDidEnd?(commit, rawText, restoreTerminalFocus)
    }

    func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        InlineRenameCommandHandler.handle(
            textView: textView,
            commandSelector: commandSelector,
            onCommit: { [weak self] in
                guard let self, let host = self.containerView.superview else { return }
                self.finish(commit: true, restoreTerminalFocus: true, in: host)
            },
            onCancel: { [weak self] in
                guard let self, let host = self.containerView.superview else { return }
                self.finish(commit: false, restoreTerminalFocus: true, in: host)
            }
        )
    }

    func controlTextDidEndEditing(_: Notification) {
        guard isEditing, let host = containerView.superview else { return }
        finish(commit: true, restoreTerminalFocus: false, resignFirstResponder: false, in: host)
    }
}

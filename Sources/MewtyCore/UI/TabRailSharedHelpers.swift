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

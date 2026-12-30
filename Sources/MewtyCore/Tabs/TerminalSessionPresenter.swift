import Foundation
import GhosttyTerminal

/// Host UI presentation delegate decoupled from `TerminalSession` so session logic never
/// invokes `NSAlert.runModal()`, `NSSound.beep()`, `NSApp.requestUserAttention`,
/// `UNUserNotificationCenter`, or `NSWorkspace.shared.open` directly.
@MainActor
public protocol TerminalSessionPresenter: AnyObject {
    var isTerminalWindowFocused: Bool { get }
    func session(_ session: TerminalSession, requestClipboardConfirmation request: TerminalClipboardConfirmationRequest)
    func session(_ session: TerminalSession, openExternalURL url: URL)
    func session(_ session: TerminalSession, didEmitNotification payload: AgentNotificationPayload)
    func sessionDidClearMainNotification(_ session: TerminalSession)
    func sessionDidClearNotifications(_ session: TerminalSession)
    func session(_ session: TerminalSession, didClearSubagentNotification subagentID: String)
    func sessionDidChangeFontSize(_ session: TerminalSession)
    func sessionDidTerminate(_ session: TerminalSession)
}

public extension TerminalSessionPresenter {
    var isTerminalWindowFocused: Bool { true }
    func session(_: TerminalSession, didEmitNotification _: AgentNotificationPayload) {}
    func sessionDidClearMainNotification(_: TerminalSession) {}
    func sessionDidClearNotifications(_: TerminalSession) {}
    func session(_: TerminalSession, didClearSubagentNotification _: String) {}
    func sessionDidChangeFontSize(_: TerminalSession) {}
    func sessionDidTerminate(_: TerminalSession) {}
}

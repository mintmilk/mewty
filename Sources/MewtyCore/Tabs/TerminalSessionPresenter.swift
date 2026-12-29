import Foundation
import GhosttyTerminal

/// Host UI presentation delegate decoupled from `TerminalSession` so session logic never
/// invokes `NSAlert.runModal()`, `NSSound.beep()`, `NSApp.requestUserAttention`,
/// `UNUserNotificationCenter`, or `NSWorkspace.shared.open` directly.
@MainActor
public protocol TerminalSessionPresenter: AnyObject {
    func session(_ session: TerminalSession, requestClipboardConfirmation request: TerminalClipboardConfirmationRequest)
    func session(_ session: TerminalSession, openExternalURL url: URL)
    func sessionRequestsUserAttention(_ session: TerminalSession, beep: Bool)
    func session(_ session: TerminalSession, didEmitNotification payload: AgentNotificationPayload)
    func sessionDidClearNotifications(_ session: TerminalSession)
}

public extension TerminalSessionPresenter {
    func session(_ session: TerminalSession, didEmitNotification payload: AgentNotificationPayload) {
        if payload.bounceDock {
            sessionRequestsUserAttention(session, beep: payload.playSound)
        }
    }

    func sessionDidClearNotifications(_: TerminalSession) {}
}

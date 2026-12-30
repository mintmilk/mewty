import AppKit

/// Confirms before interrupting a command or agent session.
@MainActor
final class CloseConfirmation {
    enum Target {
        case tab
        case window
        case app

        fileprivate var title: String {
            switch self {
            case .tab: "Close Active Tab?"
            case .window: "Close Active Terminal Window?"
            case .app: "Quit Mewty?"
            }
        }

        fileprivate var confirmButtonTitle: String {
            switch self {
            case .tab: "Close Tab"
            case .window: "Close Window"
            case .app: "Quit Mewty"
            }
        }
    }

    /// Answers for the user, instead of an alert.
    var answer: ((_ title: String, _ message: String, _ confirmButtonTitle: String) -> Bool)?

    /// Asks in a sheet, unless the window shows one already.
    func ask(
        toClose target: Target,
        with sessions: [any TabSessionProviding],
        in window: NSWindow?,
        theme: MewtyTheme,
        onConfirm: @escaping () -> Void
    ) {
        if let answer {
            if answer(target.title, Self.message(for: sessions), target.confirmButtonTitle) {
                onConfirm()
            }
            return
        }
        guard window?.attachedSheet == nil else { return }

        let alert = makeAlert(for: target, sessions: sessions, theme: theme)
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn {
                onConfirm()
            }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    /// Asks and waits for the answer.
    func confirms(closing target: Target, with sessions: [any TabSessionProviding], theme: MewtyTheme) -> Bool {
        if let answer {
            return answer(target.title, Self.message(for: sessions), target.confirmButtonTitle)
        }
        return makeAlert(for: target, sessions: sessions, theme: theme).runModal() == .alertFirstButtonReturn
    }

    private func makeAlert(for target: Target, sessions: [any TabSessionProviding], theme: MewtyTheme) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = target.title
        alert.informativeText = Self.message(for: sessions)
        alert.alertStyle = .warning
        alert.window.appearance = theme.appearance
        alert.addButton(withTitle: target.confirmButtonTitle).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }

    static func message(for sessions: [any TabSessionProviding]) -> String {
        guard let first = sessions.first else {
            return "Closing these tabs may interrupt active work."
        }
        guard sessions.count == 1 else {
            let listedNames = sessions.prefix(3).map(\.displayTitle).joined(separator: ", ")
            let overflow = sessions.count > 3 ? " and \(sessions.count - 3) more" : ""
            return "\(sessions.count) tabs still have active commands or agents (\(listedNames)\(overflow))."
        }

        let reason = if first.status == .running {
            first.agentKind == .shell
                ? "still has a running command"
                : "still has a running \(first.agentKind.displayName) agent"
        } else if first.status == .waitingInput {
            "is waiting for your input"
        } else if first.subagents.contains(where: \.isActive) {
            "still has active subagents running"
        } else if !first.activeBackgroundTasks.isEmpty {
            "still has active background tasks running"
        } else if first.agentKind != .shell {
            "still has an open \(first.agentKind.displayName) agent session"
        } else if first.sshConnection != nil {
            "still has an active SSH connection"
        } else {
            "still has a running command"
        }
        return "\"\(first.displayTitle)\" \(reason)."
    }
}

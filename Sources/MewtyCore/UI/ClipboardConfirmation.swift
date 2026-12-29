import AppKit
import GhosttyTerminal

/// Asks whether a program may read or write the clipboard, or whether a risky text may be pasted.
@MainActor
enum ClipboardConfirmation {
    private static let maxPreviewCharacters = 4096

    static func makeAlert(
        for request: TerminalClipboardConfirmationRequest,
        sessionTitle: String,
        theme: MewtyTheme
    ) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.window.appearance = theme.appearance
        switch request.kind {
        case .paste:
            alert.messageText = "Allow Pasting Potentially Unsafe Text?"
            alert.informativeText = "The clipboard text for \"\(sessionTitle)\" contains newlines or control sequences that may execute immediately."
            alert.addButton(withTitle: "Paste")
            alert.addButton(withTitle: "Cancel")
        case .osc52Read:
            alert.messageText = "Allow Terminal Program to Read Clipboard?"
            alert.informativeText = "A program in \"\(sessionTitle)\" requested access to read your macOS clipboard."
            alert.addButton(withTitle: "Allow")
            alert.addButton(withTitle: "Deny")
        case .osc52Write:
            alert.messageText = "Allow Terminal Program to Write Clipboard?"
            alert.informativeText = "A program in \"\(sessionTitle)\" requested permission to overwrite your macOS clipboard."
            alert.addButton(withTitle: "Allow")
            alert.addButton(withTitle: "Deny")
        }
        if !request.contents.isEmpty {
            alert.accessoryView = makePreview(of: request.contents)
        }
        return alert
    }

    private static func makePreview(of contents: String) -> NSView {
        let hiddenCharacters = contents.count - maxPreviewCharacters
        let text = hiddenCharacters > 0
            ? contents.prefix(maxPreviewCharacters) + "\n… (\(hiddenCharacters) more characters)"
            : contents

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 110))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 344, height: 110))
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = UITypography.monoRow
        textView.string = text
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        return scrollView
    }
}

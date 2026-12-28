import AppKit
import Foundation

/// Pure AppKit host keeping every open tab's `WispTerminalView` attached to the window
/// hierarchy so `libghostty` keeps draining background PTY I/O, while pausing Metal
/// rendering (`setSurfaceVisible(false)`) on all hidden tabs.
@MainActor
public final class TerminalStageView: NSView {
    private var mountedViews: [UUID: WispTerminalView] = [:]
    private var topConstraints: [UUID: NSLayoutConstraint] = [:]
    private var activeTabID: UUID?
    private var topInset: CGFloat = 0

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public func setTopInset(_ inset: CGFloat) {
        guard topInset != inset else { return }
        topInset = inset
        for constraint in topConstraints.values {
            constraint.constant = inset
        }
        needsLayout = true
    }

    public func sync(sessions: [TerminalSession], activeID: UUID?) {
        let validIDs = Set(sessions.map(\.id))

        // Unmount closed tabs.
        for (id, view) in mountedViews where !validIDs.contains(id) {
            view.setSurfaceVisible(false)
            view.removeFromSuperview()
            mountedViews.removeValue(forKey: id)
            topConstraints.removeValue(forKey: id)
        }

        // Mount newly created tabs.
        for session in sessions where mountedViews[session.id] == nil {
            let terminalView = session.terminalView
            terminalView.translatesAutoresizingMaskIntoConstraints = false
            terminalView.isHidden = session.id != activeID
            addSubview(terminalView)

            let top = terminalView.topAnchor.constraint(equalTo: topAnchor, constant: topInset)
            NSLayoutConstraint.activate([
                top,
                terminalView.leadingAnchor.constraint(equalTo: leadingAnchor),
                terminalView.trailingAnchor.constraint(equalTo: trailingAnchor),
                terminalView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            mountedViews[session.id] = terminalView
            topConstraints[session.id] = top
        }

        activeTabID = activeID

        // First hide & pause rendering on all inactive tabs.
        for (id, view) in mountedViews where id != activeID {
            if window?.firstResponder === view {
                window?.makeFirstResponder(nil)
            }
            view.setSurfaceVisible(false)
            view.isHidden = true
        }

        // Then reveal, sync metrics, and focus the active tab.
        if let activeID, let activeView = mountedViews[activeID] {
            activeView.isHidden = false
            activeView.setSurfaceVisible(true)
            layoutSubtreeIfNeeded()
            activeView.fitToSize()
            if window?.isKeyWindow == true {
                activeView.focusTerminal()
            }
        }
    }

    public func focusActiveTerminal() {
        guard let activeTabID, let activeView = mountedViews[activeTabID] else { return }
        activeView.focusTerminal()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.focusActiveTerminal()
        }
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        focusActiveTerminal()
    }
}

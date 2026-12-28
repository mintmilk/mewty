import AppKit
import Foundation

/// Minimal top drag strip active only when the left rail is collapsed so the user can
/// still move the window cleanly without interfering with terminal text selection.
@MainActor
private final class CollapsedTopDragStrip: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        }
    }
}

/// Primary Otty-style borderless-titlebar AppKit window controller hosting the collapsible
/// narrow left tab rail and the `TerminalStageView`.
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate {
    public let tabStore: TabStore

    private let runtime: GhosttyRuntime
    private let railView: TabRailView
    private let dividerView = NSView()
    private let stageView = TerminalStageView()
    private let collapsedDragStrip = CollapsedTopDragStrip()

    private var railWidthConstraint: NSLayoutConstraint?
    private var dividerWidthConstraint: NSLayoutConstraint?
    private var isSidebarCollapsed = false

    public init(tabStore: TabStore = TabStore(), runtime: GhosttyRuntime = .shared) {
        self.tabStore = tabStore
        self.runtime = runtime
        self.railView = TabRailView(
            backgroundColor: runtime.backgroundColor,
            isDarkTheme: runtime.isDarkBackground
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Wisp"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = nil
        window.isMovableByWindowBackground = false
        window.isOpaque = true
        window.backgroundColor = runtime.backgroundColor
        window.contentMinSize = NSSize(width: 560, height: 360)
        window.appearance = NSAppearance(named: runtime.isDarkBackground ? .darkAqua : .aqua)
        window.tabbingMode = .disallowed

        super.init(window: window)
        window.delegate = self

        setupContentHierarchy(in: window)
        bindStore()

        window.center()
        tabStore.createTab(profile: .shell())
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupContentHierarchy(in window: NSWindow) {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = runtime.backgroundColor.cgColor

        railView.translatesAutoresizingMaskIntoConstraints = false

        dividerView.wantsLayer = true
        let hairlineColor: NSColor = runtime.isDarkBackground ? .white : .black
        dividerView.layer?.backgroundColor = hairlineColor.withAlphaComponent(0.07).cgColor
        dividerView.translatesAutoresizingMaskIntoConstraints = false

        stageView.translatesAutoresizingMaskIntoConstraints = false

        collapsedDragStrip.translatesAutoresizingMaskIntoConstraints = false
        collapsedDragStrip.isHidden = true

        root.addSubview(railView)
        root.addSubview(dividerView)
        root.addSubview(stageView)
        root.addSubview(collapsedDragStrip)

        let railWidth = railView.widthAnchor.constraint(equalToConstant: TabRailView.defaultWidth)
        let dividerWidth = dividerView.widthAnchor.constraint(equalToConstant: 1)
        railWidthConstraint = railWidth
        dividerWidthConstraint = dividerWidth

        NSLayoutConstraint.activate([
            railView.topAnchor.constraint(equalTo: root.topAnchor),
            railView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            railView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            railWidth,

            dividerView.topAnchor.constraint(equalTo: root.topAnchor),
            dividerView.leadingAnchor.constraint(equalTo: railView.trailingAnchor),
            dividerView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            dividerWidth,

            stageView.topAnchor.constraint(equalTo: root.topAnchor),
            stageView.leadingAnchor.constraint(equalTo: dividerView.trailingAnchor),
            stageView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stageView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            collapsedDragStrip.topAnchor.constraint(equalTo: root.topAnchor),
            collapsedDragStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            collapsedDragStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            collapsedDragStrip.heightAnchor.constraint(equalToConstant: 28),
        ])

        window.contentView = root
    }

    private func bindStore() {
        railView.onSelectTab = { [weak self] id in
            self?.tabStore.selectTab(id: id)
        }

        tabStore.onChange = { [weak self] in
            self?.renderState()
        }

        tabStore.onLastTabClosed = { [weak self] in
            self?.window?.close()
        }
    }

    private func renderState() {
        let snapshots = tabStore.snapshots
        railView.update(snapshots: snapshots)
        stageView.sync(sessions: tabStore.terminalSessions, activeID: tabStore.activeTabID)

        if let active = tabStore.activeSession {
            window?.title = active.displayTitle
        }
    }

    // MARK: - Window Actions (Menu & Keyboard Targets)

    @objc public func newTab(_: Any?) {
        tabStore.createTab(profile: .shell())
    }

    @objc public func newClaudeTab(_: Any?) {
        tabStore.createTab(profile: .agent(.claude))
    }

    @objc public func newCodexTab(_: Any?) {
        tabStore.createTab(profile: .agent(.codex))
    }

    @objc public func newPiTab(_: Any?) {
        tabStore.createTab(profile: .agent(.pi))
    }

    @objc public func newAgyTab(_: Any?) {
        tabStore.createTab(profile: .agent(.agy))
    }

    @objc public func closeActiveTab(_: Any?) {
        tabStore.closeActiveTab()
    }

    @objc public func selectNextTab(_: Any?) {
        tabStore.selectNextTab()
    }

    @objc public func selectPreviousTab(_: Any?) {
        tabStore.selectPreviousTab()
    }

    @objc public func selectTabByMenuItem(_ sender: NSMenuItem) {
        tabStore.selectTab(atOneBasedIndex: sender.tag)
    }

    @objc public func toggleSidebar(_: Any?) {
        isSidebarCollapsed.toggle()
        railView.isHidden = isSidebarCollapsed
        dividerView.isHidden = isSidebarCollapsed
        railWidthConstraint?.constant = isSidebarCollapsed ? 0 : TabRailView.defaultWidth
        dividerWidthConstraint?.constant = isSidebarCollapsed ? 0 : 1
        collapsedDragStrip.isHidden = !isSidebarCollapsed
        // Preserve breathing room for traffic lights only when the left rail is collapsed.
        stageView.setTopInset(isSidebarCollapsed ? 28 : 0)
        window?.contentView?.layoutSubtreeIfNeeded()
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_: Notification) {
        tabStore.terminateAll()
    }
}

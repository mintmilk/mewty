import AppKit
import Foundation
import QuartzCore

// MARK: - Pooled Prompt History Row (Prompts / Outline Tab)

@MainActor
final class PromptHistoryRowView: HoverTrackingView {
    private(set) var currentEntry: PromptHistoryEntry?
    var onCopyPrompt: ((String) -> Void)?

    private var theme: MewtyTheme
    private var isSelectedRow = false

    private let indexLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let promptLabel = NSTextField(wrappingLabelWithString: "")

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        setup()
    }

    private func setup() {
        tracksOutsideKeyWindow = false
        isInteractive = true
        layer?.cornerRadius = min(theme.tabCornerRadius, UIRadius.md)
        translatesAutoresizingMaskIntoConstraints = false

        indexLabel.font = UITypography.monoCaption(weight: .medium)
        indexLabel.setContentHuggingPriority(.required, for: .horizontal)
        indexLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        indexLabel.translatesAutoresizingMaskIntoConstraints = false

        timeLabel.font = UITypography.monoCaption(weight: .regular)
        timeLabel.alignment = .right
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        promptLabel.font = UITypography.caption
        promptLabel.maximumNumberOfLines = 2
        promptLabel.lineBreakMode = .byWordWrapping
        promptLabel.cell?.truncatesLastVisibleLine = true
        promptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        promptLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        promptLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(indexLabel)
        addSubview(timeLabel)
        addSubview(promptLabel)

        NSLayoutConstraint.activate([
            indexLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            indexLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            indexLabel.trailingAnchor.constraint(lessThanOrEqualTo: timeLabel.leadingAnchor, constant: -6),

            timeLabel.centerYAnchor.constraint(equalTo: indexLabel.centerYAnchor),
            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            promptLabel.topAnchor.constraint(equalTo: indexLabel.bottomAnchor, constant: 3),
            promptLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            promptLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            promptLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
    }

    override func layout() {
        super.layout()
        let maxTextWidth = max(40, bounds.width - 16)
        if abs(promptLabel.preferredMaxLayoutWidth - maxTextWidth) > 0.5 {
            promptLabel.preferredMaxLayoutWidth = maxTextWidth
        }
    }

    func configure(
        entry: PromptHistoryEntry,
        index: Int,
        isSelected: Bool,
        theme: MewtyTheme
    ) {
        self.currentEntry = entry
        self.isSelectedRow = isSelected
        self.theme = theme

        indexLabel.stringValue = "#\(index)"
        timeLabel.stringValue = Self.timeFormatter.string(from: entry.timestamp)
        promptLabel.stringValue = entry.preview
        toolTip = entry.text
        setAccessibilityLabel("Prompt \(index): \(entry.preview)")

        syncHoverStateFromCursor()
        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    func setSelected(_ selected: Bool) {
        guard isSelectedRow != selected else { return }
        isSelectedRow = selected
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        layer?.cornerRadius = min(theme.tabCornerRadius, UIRadius.md)
        if isSelectedRow || isPressed {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            indexLabel.textColor = theme.accent.nsColor
            timeLabel.textColor = theme.tabActiveForeground.withAlpha(0.52).nsColor
            promptLabel.textColor = theme.tabActiveForeground.nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            indexLabel.textColor = theme.secondary.nsColor
            timeLabel.textColor = theme.tertiary.nsColor
            promptLabel.textColor = theme.foreground.withAlpha(0.92).nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            indexLabel.textColor = theme.tertiary.nsColor
            timeLabel.textColor = theme.tertiary.withAlpha(0.75).nsColor
            promptLabel.textColor = theme.foreground.withAlpha(0.78).nsColor
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        setPressedState(false)
        guard currentEntry != nil else {
            super.rightMouseDown(with: event)
            return
        }
        window?.commitActiveTextEditor()

        let menu = NSMenu()
        let jumpItem = NSMenuItem(title: "Jump to Prompt", action: #selector(handleJumpMenu), keyEquivalent: "")
        jumpItem.target = self
        menu.addItem(jumpItem)

        let copyItem = NSMenuItem(title: "Copy Prompt", action: #selector(handleCopyMenu), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
        syncHoverStateFromCursor()
    }

    @objc private func handleJumpMenu() {
        performAction()
    }

    @objc private func handleCopyMenu() {
        guard let text = currentEntry?.text else { return }
        onCopyPrompt?(text)
    }
}

// MARK: - Dedicated Prompts Tab View (CapsuleSearchField + Pooled Rows + Focus Preservation)

@MainActor
public final class DetailsPromptsTabView: NSView {
    /// Lightweight O(N)-hash / zero-allocation diff fingerprint so unchanged prompt lists
    /// never rebuild filtered arrays or per-prompt structs on unrelated tab metadata ticks.
    private struct RenderedSignature: Equatable {
        let tabID: UUID
        let query: String
        let selectedPromptID: String?
        let promptCount: Int
        let contentDigest: Int

        init(
            tabID: UUID,
            query: String,
            selectedPromptID: String?,
            prompts: [PromptHistoryEntry]
        ) {
            self.tabID = tabID
            self.query = query
            self.selectedPromptID = selectedPromptID
            self.promptCount = prompts.count
            var hasher = Hasher()
            for entry in prompts {
                hasher.combine(entry.id)
                hasher.combine(entry.preview)
                hasher.combine(entry.timestamp.timeIntervalSinceReferenceDate.bitPattern)
            }
            self.contentDigest = hasher.finalize()
        }
    }

    public var onJumpToPrompt: ((UUID, String) -> Void)?
    public var onRequestFocusTerminal: (() -> Void)?

    public var isFilterFieldFocused: Bool {
        if let window {
            if window.firstResponder === searchField.textField {
                return true
            }
            if let editor = searchField.textField.currentEditor(),
               window.firstResponder === editor
            {
                return true
            }
            return false
        }
        return isSearchFieldEditing
    }

    private var theme: MewtyTheme
    private let searchField = CapsuleSearchField(
        placeholder: "Filter prompts…",
        height: 26,
        font: UITypography.compactSearchInput,
        shape: .rounded(UIRadius.sm)
    )
    private let scrollView = NSScrollView()
    private let documentView = FlippedView()
    private let promptsStack = NSStackView()
    private let emptyLabel = NSTextField(
        wrappingLabelWithString: "No agent prompts yet.\nSubmitted coding agent prompts appear here for quick jump."
    )

    private lazy var rowPool = StackRowPool<PromptHistoryRowView>(in: promptsStack)
    private var visibleEntries: [(index: Int, entry: PromptHistoryEntry)] = []
    private var currentSnapshot: TabSnapshot?
    private var lastSelectedPromptID: String?
    private var lastRenderedSignature: RenderedSignature?
    private var isSearchFieldEditing = false
    private(set) var rowRenderCount = 0

    public init(theme: MewtyTheme = ThemeManager.shared.activeTheme) {
        self.theme = theme
        super.init(frame: .zero)
        setup()
        applyTheme(theme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false

        searchField.onTextChange = { [weak self] _ in
            self?.renderFilteredPrompts(force: true)
        }
        searchField.onFocusChange = { [weak self] focused in
            self?.isSearchFieldEditing = focused
        }
        searchField.onSubmit = { [weak self] _ in
            guard let self,
                  let first = self.visibleEntries.first
            else { return }
            self.activatePrompt(id: first.entry.id)
        }
        searchField.onCancel = { [weak self] in
            guard let self else { return }
            if let focusTerminal = self.onRequestFocusTerminal {
                focusTerminal()
            } else {
                self.window?.makeFirstResponder(nil)
            }
        }
        addSubview(searchField)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        promptsStack.orientation = .vertical
        promptsStack.alignment = .leading
        promptsStack.detachesHiddenViews = true
        promptsStack.spacing = 3
        promptsStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(promptsStack)

        emptyLabel.font = UITypography.caption
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            promptsStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            promptsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 8),
            promptsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -8),
            promptsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),

            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            emptyLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            emptyLabel.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 28),
        ])
    }

    public func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        searchField.applyTheme(theme)
        emptyLabel.textColor = theme.tertiary.nsColor

        for row in rowPool.rows {
            row.applyTheme(theme)
        }
    }

    /// Updates the displayed prompts while preserving keyboard focus on the active tab,
    /// and cleanly resetting stale filter/scroll state when switching to a different tab.
    public func update(snapshot: TabSnapshot?) {
        let switchedTab = currentSnapshot?.id != snapshot?.id
        if switchedTab {
            lastSelectedPromptID = nil
            if !isFilterFieldFocused && !searchField.stringValue.isEmpty {
                searchField.setText("", notify: false)
            }
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        currentSnapshot = snapshot
        renderFilteredPrompts(force: false)
    }

    // MARK: - Private Rendering (Pooled Rows)

    private func renderFilteredPrompts(force: Bool) {
        guard let snapshot = currentSnapshot else {
            lastRenderedSignature = nil
            visibleEntries = []
            rowPool.hideAll()
            emptyLabel.stringValue = "No agent prompts yet.\nSubmitted coding agent prompts appear here for quick jump."
            emptyLabel.isHidden = false
            return
        }

        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let signature = RenderedSignature(
            tabID: snapshot.id,
            query: query,
            selectedPromptID: lastSelectedPromptID,
            prompts: snapshot.promptHistory
        )
        guard force || signature != lastRenderedSignature else { return }
        lastRenderedSignature = signature
        rowRenderCount += 1

        let filtered: [(index: Int, entry: PromptHistoryEntry)] = snapshot.promptHistory.enumerated().compactMap { idx, entry in
            if query.isEmpty { return (idx + 1, entry) }
            if entry.text.lowercased().contains(query) || entry.preview.lowercased().contains(query) {
                return (idx + 1, entry)
            }
            return nil
        }
        visibleEntries = filtered

        emptyLabel.isHidden = !filtered.isEmpty
        if snapshot.promptHistory.isEmpty {
            emptyLabel.stringValue = "No agent prompts yet.\nSubmitted coding agent prompts appear here for quick jump."
        } else if filtered.isEmpty {
            emptyLabel.stringValue = "No matching prompts."
        }

        rowPool.show(filtered) {
            let row = PromptHistoryRowView(theme: theme)
            row.onAction = { [weak self, weak row] in
                guard let promptID = row?.currentEntry?.id else { return }
                self?.activatePrompt(id: promptID)
            }
            row.onCopyPrompt = { text in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            return row
        } configure: { row, item in
            row.configure(
                entry: item.entry,
                index: item.index,
                isSelected: item.entry.id == lastSelectedPromptID,
                theme: theme
            )
        }
    }

    private func activatePrompt(id promptID: String) {
        guard let tabID = currentSnapshot?.id else { return }
        lastSelectedPromptID = promptID
        for row in rowPool.visibleRows {
            row.setSelected(row.currentEntry?.id == promptID)
        }
        onJumpToPrompt?(tabID, promptID)
    }
}

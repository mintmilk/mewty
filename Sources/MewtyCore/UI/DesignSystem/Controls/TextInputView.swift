import AppKit
import Foundation
import QuartzCore

/// Recessed single-line text input with focus ring, Return-to-commit / Escape-to-revert
/// handling, dirty-checked commits, click-to-focus padding, and in-place `SurfacePalette` updates.
@MainActor
public final class TextInputView: NSView, NSTextFieldDelegate, PaletteUpdatable {
    public let textField = NSTextField()

    private var palette: SurfacePalette
    private let placeholderText: String
    private let onCommit: (String) -> Void
    private var lastCommittedValue: String
    private var isFocused = false

    public var stringValue: String {
        get { textField.stringValue }
        set {
            textField.stringValue = newValue
            lastCommittedValue = newValue
        }
    }

    public init(
        value: String,
        placeholder: String,
        width: CGFloat = 200,
        palette: SurfacePalette,
        monospaced: Bool = true,
        accessibilityLabel: String? = nil,
        onCommit: @escaping (String) -> Void
    ) {
        self.palette = palette
        self.placeholderText = placeholder
        self.onCommit = onCommit
        self.lastCommittedValue = value
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = UIRadius.md
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        textField.stringValue = value
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = monospaced ? UITypography.monoRow : UITypography.controlLabel(weight: .regular)
        textField.delegate = self
        textField.setAccessibilityLabel(accessibilityLabel ?? placeholder)
        textField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textField)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 30),
            textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.md),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.md),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        applyPalette(palette)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(textField)
        super.mouseDown(with: event)
    }

    public func setValue(_ value: String, notify: Bool = false) {
        textField.stringValue = value
        let changed = (value != lastCommittedValue)
        lastCommittedValue = value
        if notify && changed {
            onCommit(value)
        }
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        CATransaction.withoutActions {
            layer?.backgroundColor = palette.inputFill.cgColor
            layer?.borderWidth = isFocused ? 1.25 : 0.75
            layer?.borderColor = (isFocused ? palette.sidebarSearchFocusBorder : palette.inputBorder).cgColor
            textField.textColor = palette.primaryText.nsColor
            textField.placeholderAttributedString = NSAttributedString(
                string: placeholderText,
                attributes: [
                    .font: UITypography.rowSubtitle,
                    .foregroundColor: palette.tertiaryText.nsColor,
                ]
            )
        }
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidBeginEditing(_: Notification) {
        isFocused = true
        CATransaction.withoutActions {
            layer?.borderWidth = 1.25
            layer?.borderColor = palette.sidebarSearchFocusBorder.cgColor
        }
    }

    public func controlTextDidEndEditing(_: Notification) {
        isFocused = false
        CATransaction.withoutActions {
            layer?.borderWidth = 0.75
            layer?.borderColor = palette.inputBorder.cgColor
        }
        let current = textField.stringValue
        guard current != lastCommittedValue else { return }
        lastCommittedValue = current
        onCommit(current)
    }

    public func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            textField.stringValue = lastCommittedValue
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }
}

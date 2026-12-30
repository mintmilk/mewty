import AppKit
import Foundation
import QuartzCore

/// Native semantic-colored keyboard shortcut keycaps (`⌘`, `⇧`, `[`) supporting `/` alternates
/// and `–` ranges without requiring custom surface palettes.
@MainActor
public final class KeycapGroupView: NSView {
    private var capViews: [NSBox] = []
    private var capLabels: [NSTextField] = []
    private var separatorLabels: [NSTextField] = []

    public init(shortcut: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(shortcut)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = UISpacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let groups = shortcut.components(separatedBy: " / ")
        for (groupIdx, group) in groups.enumerated() {
            if groupIdx > 0 {
                let slash = makeSeparator("/")
                separatorLabels.append(slash)
                stack.addArrangedSubview(slash)
            }

            for token in Self.tokenizeKeycaps(group) {
                if token == "–" {
                    let dash = makeSeparator("–")
                    separatorLabels.append(dash)
                    stack.addArrangedSubview(dash)
                } else {
                    let (cap, label) = makeKeycap(token: token)
                    capViews.append(cap)
                    capLabels.append(label)
                    stack.addArrangedSubview(cap)
                }
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func isAccessibilityElement() -> Bool {
        true
    }

    public override func accessibilityRole() -> NSAccessibility.Role? {
        .staticText
    }

    private func makeSeparator(_ symbol: String) -> NSTextField {
        let field = NSTextField(labelWithString: symbol)
        field.font = UITypography.badge(weight: .regular)
        field.textColor = .tertiaryLabelColor
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    private func makeKeycap(token: String) -> (view: NSBox, label: NSTextField) {
        let cap = NSBox()
        cap.boxType = .custom
        cap.borderWidth = 0.75
        cap.cornerRadius = UIRadius.sm
        cap.fillColor = .controlBackgroundColor
        cap.borderColor = .separatorColor
        cap.contentViewMargins = .zero
        cap.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: token)
        label.font = UITypography.caption(weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        cap.contentView?.addSubview(label)

        let minW: CGFloat = token.count == 1 ? 22 : 32
        NSLayoutConstraint.activate([
            cap.heightAnchor.constraint(equalToConstant: 22),
            cap.widthAnchor.constraint(greaterThanOrEqualToConstant: minW),
            label.leadingAnchor.constraint(equalTo: cap.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: cap.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: cap.centerYAnchor),
        ])
        return (cap, label)
    }

    private static func tokenizeKeycaps(_ expr: String) -> [String] {
        let trimmed = expr.trimmingCharacters(in: .whitespaces)
        if trimmed.contains(" – ") {
            let parts = trimmed.components(separatedBy: " – ")
            var result: [String] = []
            for (i, part) in parts.enumerated() {
                if i > 0 { result.append("–") }
                result.append(contentsOf: tokenizeSingleCombo(part))
            }
            return result
        }
        return tokenizeSingleCombo(trimmed)
    }

    private static func tokenizeSingleCombo(_ combo: String) -> [String] {
        let modifiers: Set<Character> = ["⌘", "⇧", "⌥", "⌃"]
        var tokens: [String] = []
        var remainder = ""
        for ch in combo {
            if modifiers.contains(ch) {
                if !remainder.isEmpty {
                    tokens.append(remainder)
                    remainder = ""
                }
                tokens.append(String(ch))
            } else {
                remainder.append(ch)
            }
        }
        if !remainder.isEmpty {
            tokens.append(remainder)
        }
        return tokens
    }
}

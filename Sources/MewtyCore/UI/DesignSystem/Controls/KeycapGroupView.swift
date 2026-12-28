import AppKit
import Foundation
import QuartzCore

/// Sculpted individual keyboard keycap chips (`⌘`, `⇧`, `[`) supporting `/` alternates,
/// `–` ranges, and in-place `SurfacePalette` updates.
@MainActor
public final class KeycapGroupView: NSView, PaletteUpdatable {
    private var capViews: [NSView] = []
    private var capLabels: [NSTextField] = []
    private var separatorLabels: [NSTextField] = []

    public init(shortcut: String, palette: SurfacePalette) {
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

            let tokens = Self.tokenizeKeycaps(group)
            for token in tokens {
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

        applyPalette(palette)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func applyPalette(_ palette: SurfacePalette) {
        CATransaction.withoutActions {
            for cap in capViews {
                cap.layer?.backgroundColor = palette.controlFill.cgColor
                cap.layer?.borderColor = palette.controlBorder.cgColor
                cap.layer?.shadowOpacity = palette.isDark ? 0.35 : 0.10
            }
            for label in capLabels {
                label.textColor = palette.primaryText.withAlpha(0.88).nsColor
            }
            for sep in separatorLabels {
                sep.textColor = palette.tertiaryText.nsColor
            }
        }
    }

    private func makeSeparator(_ symbol: String) -> NSTextField {
        let field = NSTextField(labelWithString: symbol)
        field.font = UITypography.badge(weight: .regular)
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    private func makeKeycap(token: String) -> (view: NSView, label: NSTextField) {
        let cap = NSView()
        cap.wantsLayer = true
        cap.layer?.cornerRadius = UIRadius.sm
        cap.layer?.borderWidth = 0.75
        cap.layer?.shadowColor = NSColor.black.cgColor
        cap.layer?.shadowRadius = 0.5
        cap.layer?.shadowOffset = CGSize(width: 0, height: -1)
        cap.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: token)
        label.font = UITypography.caption(weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        cap.addSubview(label)

        let minW: CGFloat = token.count == 1 ? 24 : 34
        NSLayoutConstraint.activate([
            cap.heightAnchor.constraint(equalToConstant: 24),
            cap.widthAnchor.constraint(greaterThanOrEqualToConstant: minW),
            label.leadingAnchor.constraint(equalTo: cap.leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: cap.trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: cap.centerYAnchor),
        ])
        return (cap, label)
    }

    private static func tokenizeKeycaps(_ expr: String) -> [String] {
        let trimmed = expr.trimmingCharacters(in: .whitespaces)
        // Multi-word named keys like "Escape Key", "Right Arrow", "Tab or Right Arrow"
        if trimmed.contains(" ") && !trimmed.contains("–") {
            return [trimmed]
        }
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

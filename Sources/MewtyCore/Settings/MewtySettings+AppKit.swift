import AppKit
import Foundation

/// Opens a working directory in VS Code when installed, falling back to Finder otherwise.
@MainActor
public enum WorkingDirectoryOpener {
    public static let vsCodeBundleIdentifier = "com.microsoft.VSCode"

    public enum OpenOutcome: Equatable, Sendable {
        case openedInVSCode(applicationURL: URL, targetURL: URL)
        case revealedInFinder(targetURL: URL)
    }

    public static var isVSCodeInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: vsCodeBundleIdentifier) != nil
    }

    @discardableResult
    public static func openInVSCodeOrFinder(
        path: String,
        findApplication: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        openWithApplication: ([URL], URL) -> Void = { urls, appURL in
            NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        },
        revealInFinder: ([URL]) -> Void = { urls in
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    ) -> OpenOutcome {
        let expanded = PathUtils.expandTilde(path)
        let url = URL(fileURLWithPath: expanded)
        if let appURL = findApplication(vsCodeBundleIdentifier) {
            openWithApplication([url], appURL)
            return .openedInVSCode(applicationURL: appURL, targetURL: url)
        }
        revealInFinder([url])
        return .revealedInFinder(targetURL: url)
    }
}

public extension MewtySettingsValues {
    /// Single source of truth for resolving the active terminal `NSFont` across overlays
    /// and settings previews. Honors explicit `fontFamily` / `fontSize` overrides, then
    /// inherited Ghostty user-config values, then JetBrains Mono / system monospace.
    func resolveTerminalFont(
        clampedTo range: ClosedRange<CGFloat> = 9 ... 28,
        fallbackFontFamily: String? = nil,
        fallbackFontSize: CGFloat? = nil
    ) -> NSFont {
        let rawSize: CGFloat = if let explicit = clampedFontSize {
            CGFloat(explicit)
        } else if let fallback = fallbackFontSize, fallback.isFinite, fallback > 0 {
            fallback
        } else {
            CGFloat(MewtySettingsValues.defaultFallbackFontSize)
        }
        let clampedSize = min(max(rawSize, range.lowerBound), range.upperBound)

        let explicitFamily = fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        let ghosttyFamily = fallbackFontFamily?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestedFamily = !explicitFamily.isEmpty ? explicitFamily : ghosttyFamily

        if !requestedFamily.isEmpty {
            if let matched = Self.matchFont(familyOrName: requestedFamily, size: clampedSize) {
                return matched
            }
        }

        for name in ["JetBrainsMono-Regular", "JetBrains Mono"] {
            if let jb = NSFont(name: name, size: clampedSize) {
                return jb
            }
        }

        return NSFont.monospacedSystemFont(ofSize: clampedSize, weight: .regular)
    }

    private static func matchFont(
        familyOrName family: String,
        size: CGFloat
    ) -> NSFont? {
        if let custom = NSFont(name: family, size: size) {
            return custom
        }
        let familyDescriptor = NSFontDescriptor(fontAttributes: [.family: family])
        if let matched = NSFont(descriptor: familyDescriptor, size: size),
           matched.familyName?.caseInsensitiveCompare(family) == .orderedSame
        {
            return matched
        }
        return nil
    }
}

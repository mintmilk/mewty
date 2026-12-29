import Darwin
import Foundation

/// Shared path normalization, canonicalization, and home-directory abbreviation helpers.
public enum PathUtils {
    /// Trims whitespace and trailing path separators (preserving root `"/"`).
    public static func normalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// Expands leading `~` against the provided home directory.
    public static func expandTilde(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        // Absolute paths from Launch Services can end in literal whitespace.
        if path.hasPrefix("/") { return path }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("~") else { return trimmed }
        let home = normalize(homeDirectory.path)
        if trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") {
            return home + String(trimmed.dropFirst(1))
        }
        return (trimmed as NSString).expandingTildeInPath
    }

    /// Resolves tilde, `.` / `..`, and symlinks via POSIX `realpath(3)`. When the leaf path does
    /// not yet exist on disk (e.g. a newly awaited transcript under `/tmp/...` where `/tmp -> /private/tmp`),
    /// resolves symlinks on the deepest existing ancestor so pre-creation and post-creation canonical paths match.
    public static func canonicalPath(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let expanded = expandTilde(path, homeDirectory: homeDirectory)
        guard !expanded.isEmpty else { return "" }

        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL
        if let resolved = realpathString(standardized.path) {
            return normalize(resolved)
        }

        // Walk up to the deepest existing ancestor so symlinked parent dirs (`/tmp`, `/var`,
        // custom symlinks) canonicalize consistently even before the target file is created.
        var cursor = standardized
        var missingComponents: [String] = []
        while cursor.path != "/" && !cursor.path.isEmpty {
            let component = cursor.lastPathComponent
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            missingComponents.append(component)
            cursor = parent
            if let resolvedAncestor = realpathString(cursor.path) {
                var joined = URL(fileURLWithPath: resolvedAncestor)
                for part in missingComponents.reversed() {
                    joined.appendPathComponent(part)
                }
                return normalize(joined.path)
            }
        }
        return normalize(standardized.path)
    }

    private static func realpathString(_ path: String) -> String? {
        guard let cStr = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(cStr) }
        return String(cString: cStr)
    }

    /// A directory with its links resolved and as given, as programs write down either.
    public static func spellings(of path: String) -> [String] {
        let given = normalize(path)
        let canonical = canonicalPath(path)
        return (canonical == given ? [given] : [canonical, given]).filter { !$0.isEmpty }
    }

    /// Safely abbreviates a leading home directory prefix into `~` without corrupting
    /// overlapping usernames (e.g. `/Users/lin` vs `/Users/linyi`) or non-prefix matches.
    public static func abbreviateHome(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let home = normalize(homeDirectory.path)
        guard !home.isEmpty, home != "/" else { return path }
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

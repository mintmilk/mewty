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

    /// Resolves tilde, `.` / `..`, and symlinks when the path exists on disk.
    public static func canonicalPath(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let expanded = expandTilde(path, homeDirectory: homeDirectory)
        guard !expanded.isEmpty else { return "" }
        let url = URL(fileURLWithPath: expanded)
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        return normalize(resolved)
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

import Darwin
import Foundation

/// Shared path normalization, canonicalization, and home-directory abbreviation helpers.
public enum PathUtils {
    /// Strips trailing path separators while preserving root `"/"` and NEVER trimming legal
    /// filename characters such as leading or trailing spaces.
    public static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// Expands leading `~` against the provided home directory without trimming legal
    /// trailing spaces in filesystem paths.
    public static func expandTilde(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        // Absolute paths from the filesystem, URLs, or Launch Services may contain literal whitespace.
        if path.hasPrefix("/") { return path }
        guard path.hasPrefix("~") else { return path }
        let home = normalize(homeDirectory.path)
        if path == "~" {
            return home
        }
        if path.hasPrefix("~/") {
            return home + String(path.dropFirst(1))
        }
        return (path as NSString).expandingTildeInPath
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

    /// Concise display name for a working directory in plain shell tabs:
    /// `~` for the home directory, `/` for root, or the current directory's basename.
    public static func directoryDisplayName(
        _ path: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let normalizedPath = normalize(path)
        guard !normalizedPath.isEmpty else { return "~" }
        let normalizedHome = normalize(homeDirectory)
        if !normalizedHome.isEmpty && normalizedPath == normalizedHome {
            return "~"
        }
        if normalizedPath == "/" {
            return "/"
        }
        let last = (normalizedPath as NSString).lastPathComponent
        return last.isEmpty ? normalizedPath : last
    }
}

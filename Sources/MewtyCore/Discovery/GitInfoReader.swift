import Foundation

/// Zero-subprocess Git metadata reader.
/// Resolves repository root and active branch/HEAD directly from `.git/HEAD` (< 0.05ms, 0% CPU).
public enum GitInfoReader {
    public struct GitRepoInfo: Equatable, Sendable {
        public let rootPath: String
        public let branch: String?

        public init(rootPath: String, branch: String?) {
            self.rootPath = rootPath
            self.branch = branch
        }
    }

    /// Walks parent directories from `path` up to `maxDepth` levels to find the nearest
    /// `.git` directory or worktree `.git` pointer file without spawning a `git` subprocess.
    public static func findGitRoot(
        for path: String,
        maxDepth: Int = 32,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        let expanded = PathUtils.expandTilde(path)
        guard expanded.hasPrefix("/"), maxDepth > 0 else { return nil }
        var current = PathUtils.normalize(URL(fileURLWithPath: expanded).standardizedFileURL.path)
        guard current.hasPrefix("/") else { return nil }

        for _ in 0 ..< maxDepth {
            if current == "/" || current.isEmpty {
                return nil
            }
            let gitMarker = current + "/.git"
            if fileExists(gitMarker) {
                return current
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == current {
                return nil
            }
            current = parent
        }
        return nil
    }

    public static func read(for workingDirectory: String) -> GitRepoInfo? {
        guard let root = findGitRoot(for: workingDirectory) else {
            return nil
        }
        let branch = readHeadBranch(gitRoot: root)
        return GitRepoInfo(rootPath: root, branch: branch)
    }

    public static func readHeadBranch(gitRoot: String) -> String? {
        guard let gitDir = resolveGitDirectory(gitRoot: gitRoot) else { return nil }
        let headPath = URL(fileURLWithPath: gitDir, isDirectory: true).appendingPathComponent("HEAD").path
        guard let data = POSIXFileReader.readPrefix(atPath: headPath, maxBytes: 4096) else { return nil }
        let raw = String(decoding: data, as: UTF8.self)
        return parseHeadContents(raw)
    }

    /// Parses raw `.git/HEAD` text into a branch/tag name or 7-character detached commit SHA.
    /// Detached commit hashes are validated as strict 40-char (SHA-1) or 64-char (SHA-256) hex strings.
    public static func parseHeadContents(_ raw: String) -> String? {
        guard let firstLine = firstNonEmptyLine(in: raw) else { return nil }

        if firstLine.hasPrefix("ref:") {
            let ref = firstLine.dropFirst(4).trimmingCharacters(in: .whitespaces)
            if ref.hasPrefix("refs/heads/") {
                let branch = String(ref.dropFirst("refs/heads/".count))
                return branch.isEmpty ? nil : branch
            }
            if ref.hasPrefix("refs/tags/") {
                let tag = String(ref.dropFirst("refs/tags/".count))
                return tag.isEmpty ? nil : tag
            }
            return ref.isEmpty ? nil : ref
        }

        // Detached HEAD commit hash (SHA-1: 40 hex chars, SHA-256: 64 hex chars).
        let length = firstLine.count
        guard (length == 40 || length == 64),
              firstLine.unicodeScalars.allSatisfy(isASCIIHexDigit)
        else {
            return nil
        }
        return String(firstLine.prefix(7))
    }

    private static func resolveGitDirectory(gitRoot: String) -> String? {
        let dotGitPath = (gitRoot as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGitPath, isDirectory: &isDir) else {
            return nil
        }
        if isDir.boolValue {
            return dotGitPath
        }
        // Git worktree / submodule `.git` pointer file: bounded read of the first non-empty line.
        guard let data = POSIXFileReader.readPrefix(atPath: dotGitPath, maxBytes: 4096) else {
            return nil
        }
        let content = String(decoding: data, as: UTF8.self)
        guard let firstLine = firstNonEmptyLine(in: content),
              firstLine.lowercased().hasPrefix("gitdir:")
        else {
            return nil
        }
        let rawTarget = firstLine.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !rawTarget.isEmpty else { return nil }
        if rawTarget.hasPrefix("/") {
            return rawTarget
        }
        return URL(fileURLWithPath: gitRoot, isDirectory: true)
            .appendingPathComponent(rawTarget)
            .standardizedFileURL
            .path
    }

    private static func firstNonEmptyLine(in raw: String) -> String? {
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func isASCIIHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return (value >= 0x30 && value <= 0x39) // 0-9
            || (value >= 0x41 && value <= 0x46) // A-F
            || (value >= 0x61 && value <= 0x66) // a-f
    }
}

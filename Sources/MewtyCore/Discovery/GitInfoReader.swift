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

    public static func read(for workingDirectory: String) -> GitRepoInfo? {
        guard let root = AgentClassifier.defaultGitRoot(for: workingDirectory) else {
            return nil
        }
        let branch = readHeadBranch(gitRoot: root)
        return GitRepoInfo(rootPath: root, branch: branch)
    }

    public static func readHeadBranch(gitRoot: String) -> String? {
        guard let gitDir = resolveGitDirectory(gitRoot: gitRoot) else { return nil }
        let headURL = URL(fileURLWithPath: gitDir, isDirectory: true).appendingPathComponent("HEAD")
        guard let raw = try? String(contentsOf: headURL, encoding: .utf8) else { return nil }
        return parseHeadContents(raw)
    }

    /// Parses raw `.git/HEAD` text into a branch name or 7-character detached commit SHA.
    public static func parseHeadContents(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("ref:") {
            let ref = trimmed.dropFirst(4).trimmingCharacters(in: .whitespaces)
            if ref.hasPrefix("refs/heads/") {
                return String(ref.dropFirst("refs/heads/".count))
            }
            if ref.hasPrefix("refs/tags/") {
                return String(ref.dropFirst("refs/tags/".count))
            }
            return ref.isEmpty ? nil : ref
        }

        // Detached HEAD commit hash
        return String(trimmed.prefix(7))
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
        // Git worktree / submodule `.git` file: `gitdir: /path/to/gitdir`
        guard let content = try? String(contentsOfFile: dotGitPath, encoding: .utf8) else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("gitdir:") else { return nil }
        let rawTarget = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !rawTarget.isEmpty else { return nil }
        if rawTarget.hasPrefix("/") {
            return rawTarget
        }
        return URL(fileURLWithPath: gitRoot, isDirectory: true)
            .appendingPathComponent(rawTarget)
            .standardizedFileURL
            .path
    }
}

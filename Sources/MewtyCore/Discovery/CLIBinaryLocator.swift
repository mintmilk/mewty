import Foundation

/// Zero-subprocess, read-only lookup for coding-agent CLI executables on disk.
public enum CLIBinaryLocator {
    /// Returns `true` when `path` exists as a non-directory executable file.
    public static func isExecutableRegularFile(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        return fm.fileExists(atPath: path, isDirectory: &isDir)
            && !isDir.boolValue
            && fm.isExecutableFile(atPath: path)
    }

    /// Fast, zero-subprocess lookup for a CLI executable across `PATH` and common macOS tool paths
    /// (Homebrew, `~/.local/bin`, npm/bun globals, and agent-specific bin folders).
    public static func locateCLI(
        named executableName: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let trimmed = executableName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let home = homeDirectory.path
        var searchDirs: [String] = []

        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                searchDirs.append(String(dir))
            }
        }

        // Standard GUI-app fallback directories missing from launchd's minimal PATH.
        searchDirs.append(contentsOf: [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin",
            "\(home)/.cargo/bin",
            "\(home)/.pi/agent/bin",
            "\(home)/.gemini/antigravity-cli/bin",
        ])

        var seen = Set<String>()
        for dir in searchDirs {
            let normalizedDir = PathUtils.normalize(
                PathUtils.expandTilde(dir, homeDirectory: homeDirectory)
            )
            guard !normalizedDir.isEmpty, seen.insert(normalizedDir).inserted else { continue }
            let candidate = "\(normalizedDir)/\(trimmed)"
            if isExecutableRegularFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

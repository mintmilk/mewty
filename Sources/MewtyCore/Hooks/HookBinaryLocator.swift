import Foundation

/// Single source of truth for locating Mewty's `mewty-hook` helper binary and coding-agent CLIs
/// on disk without spawning subprocesses.
public enum HookBinaryLocator {
    /// Resolves the first existing executable `mewty-hook` helper binary.
    ///
    /// - Parameter includeDevAndSystemFallbacks: When `true` (default), checks app bundle helpers,
    ///   adjacent dev outputs (`build/Mewty.app`, `.build/`), `/Applications/Mewty.app`, and `PATH`.
    ///   When `false`, restricts lookup to the current app bundle and adjacent executable directory
    ///   (used for `MEWTY_HOOK_BIN` injection inside terminal surfaces).
    public static func locateHookBinary(includeDevAndSystemFallbacks: Bool = true) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []

        if let bundleExec = Bundle.main.executableURL {
            candidates.append(
                bundleExec
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .appendingPathComponent("Helpers/mewty-hook")
                    .path
            )
            candidates.append(
                bundleExec
                    .deletingLastPathComponent()
                    .appendingPathComponent("mewty-hook")
                    .path
            )
        }

        candidates.append(
            Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/mewty-hook")
                .path
        )

        if includeDevAndSystemFallbacks {
            let cwd = fm.currentDirectoryPath
            candidates.append(cwd + "/build/Mewty.app/Contents/Helpers/mewty-hook")
            candidates.append(cwd + "/.build/release/mewty-hook")
            candidates.append(cwd + "/.build/debug/mewty-hook")
            candidates.append("/Applications/Mewty.app/Contents/Helpers/mewty-hook")
            candidates.append(
                fm.homeDirectoryForCurrentUser
                    .appendingPathComponent("Applications/Mewty.app/Contents/Helpers/mewty-hook")
                    .path
            )

            if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
                for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                    candidates.append(String(dir) + "/mewty-hook")
                }
            }
        }

        var seen = Set<String>()
        for candidate in candidates {
            let normalized = PathUtils.normalize(candidate)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            if fm.isExecutableFile(atPath: normalized) {
                return normalized
            }
        }
        return nil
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

        let fm = FileManager.default
        let home = homeDirectory.path
        var searchDirs: [String] = []

        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                searchDirs.append(String(dir))
            }
        }

        // Standard GUI-app fallback directories missing from launchd's minimal PATH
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
            let normalizedDir = PathUtils.normalize(PathUtils.expandTilde(dir))
            guard !normalizedDir.isEmpty, seen.insert(normalizedDir).inserted else { continue }
            let candidate = "\(normalizedDir)/\(trimmed)"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

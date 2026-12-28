import Foundation

/// Data-driven catalog of path-primary shell commands and curated multi-level
/// single-token subcommands & flags used by `ShellAutocompleteEngine`.
public enum BuiltInCommandCatalog {
    /// Commands whose non-flag arguments are primarily filesystem paths in the current directory.
    public static let pathPrimaryCommands: Set<String> = [
        "cd", "pushd", "ls", "ll", "la", "open", "cat", "less", "bat", "head", "tail",
        "vim", "nvim", "vi", "nano", "code", "cursor", "zed",
        "rm", "cp", "mv", "mkdir", "rmdir", "touch", "stat", "file", "du", "tree",
        "chmod", "chown", "source", ".",
    ]

    /// Curated single-token subcommands & flags keyed by normalized lowercase preceding tokens.
    public static let nextTokensByPrefix: [String: [String]] = [
        "git": [
            "status", "diff", "commit", "add", "checkout", "switch",
            "branch", "pull", "push", "log", "stash", "rebase",
            "merge", "reset", "fetch", "cherry-pick", "show", "tag", "clone",
        ],
        "git commit": ["-m", "--amend", "--no-edit", "-a", "--fixup"],
        "git log": ["--oneline", "-n", "--stat", "--graph", "--all"],
        "git diff": ["--staged", "--cached", "--stat", "--name-only"],
        "git push": ["origin", "-u", "--force-with-lease", "--tags"],
        "git pull": ["--rebase", "origin"],
        "git stash": ["pop", "list", "apply", "drop", "push"],
        "git reset": ["--soft", "--hard", "HEAD~1"],
        "git branch": ["-a", "-d", "-D", "-m"],
        "git checkout": ["-b", "-"],
        "git switch": ["-c", "-"],

        "swift": ["build", "test", "run", "package", "format"],
        "swift build": ["-c", "--release", "--show-bin-path"],
        "swift test": ["--filter", "--parallel", "--list-tests"],
        "swift package": ["update", "resolve", "clean", "reset", "init", "show-dependencies"],

        "docker": ["ps", "compose", "images", "exec", "build", "logs", "stop", "rm", "run", "pull"],
        "docker compose": ["up", "down", "logs", "ps", "build", "restart", "exec"],
        "docker compose up": ["-d", "--build", "--force-recreate"],
        "docker compose logs": ["-f", "--tail"],
        "docker exec": ["-it"],

        "npm": ["run", "install", "ci", "test", "exec", "init", "publish", "update"],
        "npm run": ["dev", "build", "test", "lint", "start", "typecheck"],
        "pnpm": ["dev", "build", "test", "install", "add", "remove", "run", "dlx", "exec"],
        "yarn": ["dev", "build", "test", "install", "add", "remove", "run"],

        "cargo": ["build", "run", "test", "check", "clippy", "fmt", "add", "update", "clean"],
        "cargo build": ["--release"],
        "cargo test": ["--release", "--nocapture"],

        "brew": ["install", "uninstall", "upgrade", "update", "search", "list", "info", "services", "cleanup"],
        "brew services": ["list", "start", "stop", "restart"],

        "gh": ["pr", "issue", "repo", "auth", "run", "workflow"],
        "gh pr": ["list", "create", "view", "checkout", "merge", "diff", "checks"],
        "gh issue": ["list", "create", "view", "close"],
        "gh repo": ["view", "clone", "create"],

        "kubectl": ["get", "describe", "logs", "apply", "delete", "exec", "config"],
        "kubectl get": ["pods", "svc", "nodes", "deployments", "ingress", "ns"],
        "kubectl logs": ["-f", "--tail"],

        "conda": ["activate", "deactivate", "env", "install", "create", "list", "remove"],
        "conda env": ["list", "create", "remove", "export"],
        "pixi": ["run", "shell", "add", "install", "update", "list", "init"],
        "uv": ["run", "sync", "add", "venv", "pip", "python", "tool"],
        "uv pip": ["install", "uninstall", "list", "freeze"],

        "claude": ["--resume", "--continue", "--model", "mcp", "--print"],
        "claude mcp": ["list", "add", "remove"],
        "codex": ["--resume", "--model", "exec", "login"],
    ]

    public static func nextTokens(forNormalizedPrecedingKey key: String) -> [String] {
        nextTokensByPrefix[key] ?? []
    }
}

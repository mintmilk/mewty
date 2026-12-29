import Foundation

/// The facts about one coding agent that are plain data. What its files mean is up to its
/// `AgentLogAdapter`.
public struct AgentDescriptor {
    /// How the user can move an agent's directory somewhere else.
    public struct DirectoryOverride {
        public let environmentVariable: String
        public let setting: WritableKeyPath<MewtySettingsValues, String>
        /// What Settings calls the directory, by itself and out of context.
        public let title: String
        public let fullTitle: String
    }

    public let title: String
    /// Where the agent keeps its files, relative to the home directory.
    public let defaultDirectory: String
    public let directoryOverride: DirectoryOverride?
    /// Where its sessions are within that directory, and what Settings calls the place.
    public let sessionsSubdirectory: String
    public let sessionsTitle: String
    /// Ways it begins a window title with its own name, in lowercase.
    public let windowTitlePrefixes: [String]
}

public extension AgentKind {
    var descriptor: AgentDescriptor? {
        switch self {
        case .claude:
            AgentDescriptor(
                title: "Claude Code",
                defaultDirectory: ".claude",
                directoryOverride: .init(
                    environmentVariable: "CLAUDE_CONFIG_DIR",
                    setting: \.claudeConfigDir,
                    title: "Config Directory",
                    fullTitle: "Claude Config Directory"
                ),
                sessionsSubdirectory: "projects",
                sessionsTitle: "Projects",
                windowTitlePrefixes: [
                    "claude code - ", "claude code · ", "claude code — ", "claude code: ",
                    "claude - ", "claude · ", "claude — ", "claude: ",
                ]
            )
        case .codex:
            AgentDescriptor(
                title: "Codex",
                defaultDirectory: ".codex",
                directoryOverride: .init(
                    environmentVariable: "CODEX_HOME",
                    setting: \.codexHomeDir,
                    title: "Home Directory",
                    fullTitle: "Codex Home Directory"
                ),
                sessionsSubdirectory: "sessions",
                sessionsTitle: "Sessions",
                windowTitlePrefixes: [
                    "codex cli - ", "codex cli · ", "codex cli — ", "codex cli: ",
                    "codex - ", "codex · ", "codex — ", "codex: ",
                ]
            )
        case .pi:
            AgentDescriptor(
                title: "Pi",
                defaultDirectory: ".pi/agent",
                directoryOverride: nil,
                sessionsSubdirectory: "sessions",
                sessionsTitle: "Sessions",
                windowTitlePrefixes: ["π - ", "π · ", "π — ", "pi - ", "pi · ", "pi — "]
            )
        case .agy:
            AgentDescriptor(
                title: "Agy",
                defaultDirectory: ".gemini/antigravity-cli",
                directoryOverride: nil,
                sessionsSubdirectory: "",
                sessionsTitle: "Data Directory",
                windowTitlePrefixes: [
                    "antigravity cli - ", "antigravity cli · ", "antigravity cli — ", "antigravity cli: ",
                    "antigravity - ", "antigravity · ", "antigravity — ", "antigravity: ",
                    "agy - ", "agy · ", "agy — ", "agy: ",
                ]
            )
        case .shell:
            nil
        }
    }
}

// MARK: - Locating an Agent's Files

public extension AgentDescriptor {
    /// The environment variables that decide where agents keep their files.
    static var directoryVariables: Set<String> {
        Set(AgentKind.codingAgents.compactMap { $0.descriptor?.directoryOverride?.environmentVariable } + ["HOME"])
    }

    /// Where an agent started now would keep its files.
    func directory(
        settings: MewtySettingsValues,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        let configured = directoryOverride.map { settings[keyPath: $0.setting] } ?? ""
        return resolve(configured, homeDirectory: homeDirectory)
            ?? directory(environment: environment, homeDirectory: homeDirectory)
    }

    /// Where a running agent keeps its files, going by the environment of its own process. That
    /// already has the directory from Settings, unless the user's shell set another one since.
    func directory(ofAgentWith environment: [String: String]) -> URL {
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        return directory(
            environment: environment,
            homeDirectory: home ?? FileManager.default.homeDirectoryForCurrentUser
        )
    }

    private func directory(environment: [String: String], homeDirectory: URL) -> URL {
        let configured = directoryOverride.flatMap { environment[$0.environmentVariable] } ?? ""
        return resolve(configured, homeDirectory: homeDirectory)
            ?? homeDirectory.appendingPathComponent(defaultDirectory, isDirectory: true)
    }

    private func resolve(_ path: String, homeDirectory: URL) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = PathUtils.normalize(PathUtils.expandTilde(trimmed, homeDirectory: homeDirectory))
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }
}

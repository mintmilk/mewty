import Foundation

/// Semantic readiness state of one coding agent's read-only observation shown in Settings -> Agents.
public enum AgentIntegrationStatus: Equatable, Sendable {
    /// Agent CLI detected on PATH and automatic read-only transcript/status observation is active.
    case ready
    /// Agent CLI detected on PATH, but transcript tracking is paused (terminal status only).
    case basic
    /// Agent CLI executable was not detected on PATH or standard install directories.
    case cliMissing
}

/// Live read-only inspection snapshot of one coding agent shown in Settings -> Agents.
public struct AgentIntegrationSnapshot: Equatable, Sendable {
    public let agentKind: AgentKind
    public let displayTitle: String
    public let cliName: String
    public let cliExecutablePath: String?
    public let configDirectoryPath: String
    public let configDirectoryExists: Bool
    public let configEnvVarName: String?
    public let autoDiscoverEnabled: Bool

    public var isCLIInstalled: Bool {
        cliExecutablePath != nil
    }

    public var abbreviatedCLIPath: String? {
        cliExecutablePath.map { PathUtils.abbreviateHome($0) }
    }

    public var abbreviatedConfigDirectory: String {
        PathUtils.abbreviateHome(configDirectoryPath)
    }

    public var integrationStatus: AgentIntegrationStatus {
        guard isCLIInstalled else {
            return .cliMissing
        }
        return autoDiscoverEnabled ? .ready : .basic
    }

    public var statusBadgeText: String {
        switch integrationStatus {
        case .ready: "Ready"
        case .basic: "Basic"
        case .cliMissing: "CLI Missing"
        }
    }
}

/// Canonical per-agent read-only metadata and readiness inspector (never mutates agent files).
public enum AgentIntegrationDescriptor {
    public static func displayTitle(for kind: AgentKind) -> String {
        kind.displayTitle
    }

    public static func configEnvVarName(for kind: AgentKind) -> String? {
        switch kind {
        case .claude: "CLAUDE_CONFIG_DIR"
        case .codex: "CODEX_HOME"
        case .pi, .agy, .shell: nil
        }
    }

    public static func defaultConfigSubpath(for kind: AgentKind) -> String {
        switch kind {
        case .claude: ".claude"
        case .codex: ".codex"
        case .pi: ".pi/agent"
        case .agy: ".gemini/antigravity-cli"
        case .shell: ""
        }
    }

    public static func resolvedConfigDirectory(
        for kind: AgentKind,
        settings: MewtySettingsValues,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        switch kind {
        case .claude:
            let custom = settings.claudeConfigDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                return PathUtils.normalize(PathUtils.expandTilde(custom, homeDirectory: homeDirectory))
            }
            if let envDir = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envDir.isEmpty
            {
                return PathUtils.normalize(PathUtils.expandTilde(envDir, homeDirectory: homeDirectory))
            }
        case .codex:
            let custom = settings.codexHomeDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                return PathUtils.normalize(PathUtils.expandTilde(custom, homeDirectory: homeDirectory))
            }
            if let envDir = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envDir.isEmpty
            {
                return PathUtils.normalize(PathUtils.expandTilde(envDir, homeDirectory: homeDirectory))
            }
        case .pi, .agy, .shell:
            break
        }
        return homeDirectory
            .appendingPathComponent(defaultConfigSubpath(for: kind), isDirectory: true)
            .path
    }

    /// Inspects all supported coding agents for Settings -> Agents without spawning subprocesses
    /// or modifying any external agent configuration.
    public static func inspectAll(
        settings: MewtySettingsValues,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        checkDirectoryExists: Bool = true,
        cliLocator: (String) -> String? = { CLIBinaryLocator.locateCLI(named: $0) }
    ) -> [AgentIntegrationSnapshot] {
        let fm = FileManager.default
        return AgentKind.codingAgents.map { kind in
            let cliName = kind.cliName ?? kind.rawValue
            let configDir = resolvedConfigDirectory(
                for: kind,
                settings: settings,
                environment: environment,
                homeDirectory: homeDirectory
            )
            let dirExists: Bool
            if checkDirectoryExists {
                var isDir: ObjCBool = false
                dirExists = fm.fileExists(atPath: configDir, isDirectory: &isDir) && isDir.boolValue
            } else {
                dirExists = true
            }

            return AgentIntegrationSnapshot(
                agentKind: kind,
                displayTitle: displayTitle(for: kind),
                cliName: cliName,
                cliExecutablePath: cliLocator(cliName),
                configDirectoryPath: configDir,
                configDirectoryExists: dirExists,
                configEnvVarName: configEnvVarName(for: kind),
                autoDiscoverEnabled: settings.autoDiscoverTranscriptPrompts
            )
        }
    }
}

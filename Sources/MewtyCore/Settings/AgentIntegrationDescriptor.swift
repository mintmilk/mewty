import Foundation

/// How Mewty integrates with a given coding agent for status, prompt history, and subagent trees.
public enum AgentIntegrationMechanism: Equatable, Sendable {
    /// Supports native lifecycle hooks (sub-millisecond IPC) with automatic kqueue transcript fallback.
    case lifecycleHooks
    /// Integrates automatically via zero-hook kqueue transcript tailing + OSC terminal telemetry.
    case zeroHookTelemetry
}

/// Live inspection snapshot of one coding agent's integration readiness shown in Settings -> Agents.
public struct AgentIntegrationSnapshot: Equatable, Sendable {
    public let agentKind: AgentKind
    public let displayTitle: String
    public let cliName: String
    public let mechanism: AgentIntegrationMechanism
    public let cliExecutablePath: String?
    public let configDirectoryPath: String
    public let configEnvVarName: String?
    public let hooksInstalled: Bool
    public let hookBinaryAvailable: Bool
    public let autoDiscoverEnabled: Bool

    public var isCLIInstalled: Bool {
        cliExecutablePath != nil
    }

    public var abbreviatedConfigDirectory: String {
        PathUtils.abbreviateHome(configDirectoryPath)
    }

    public var statusBadgeText: String {
        switch mechanism {
        case .lifecycleHooks:
            if hooksInstalled { return "Hooks Active" }
            if !hookBinaryAvailable { return "Helper Missing" }
            return autoDiscoverEnabled ? "Auto" : "Not Installed"
        case .zeroHookTelemetry:
            if !autoDiscoverEnabled { return "Transcripts Off" }
            return isCLIInstalled ? "Auto" : "Not Found"
        }
    }

    public var isHealthy: Bool {
        switch mechanism {
        case .lifecycleHooks:
            return hooksInstalled
        case .zeroHookTelemetry:
            return autoDiscoverEnabled && isCLIInstalled
        }
    }
}

/// Canonical per-agent metadata and readiness inspector unifying Settings UI and config paths.
public enum AgentIntegrationDescriptor {
    public static func displayTitle(for kind: AgentKind) -> String {
        switch kind {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .pi: "Pi"
        case .agy: "Agy"
        case .shell: "Shell"
        }
    }

    public static func mechanism(for kind: AgentKind) -> AgentIntegrationMechanism {
        switch kind {
        case .claude: .lifecycleHooks
        case .codex, .pi, .agy, .shell: .zeroHookTelemetry
        }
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
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        switch kind {
        case .claude:
            let custom = settings.claudeConfigDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                return PathUtils.normalize(PathUtils.expandTilde(custom))
            }
        case .codex:
            let custom = settings.codexHomeDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                return PathUtils.normalize(PathUtils.expandTilde(custom))
            }
        case .pi, .agy, .shell:
            break
        }
        return homeDirectory
            .appendingPathComponent(defaultConfigSubpath(for: kind), isDirectory: true)
            .path
    }

    /// Inspects all supported coding agents for Settings -> Agents without spawning subprocesses.
    public static func inspectAll(
        settings: MewtySettingsValues,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        hookBinaryPath: String? = HookBinaryLocator.locateHookBinary(),
        cliLocator: (String) -> String? = { HookBinaryLocator.locateCLI(named: $0) }
    ) -> [AgentIntegrationSnapshot] {
        let hookAvailable = !(hookBinaryPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        return AgentKind.codingAgents.map { kind in
            let cliName = kind.cliName ?? kind.rawValue
            let configDir = resolvedConfigDirectory(
                for: kind,
                settings: settings,
                homeDirectory: homeDirectory
            )
            let hooksInstalled: Bool
            if kind == .claude {
                let url = ClaudeHookInstaller.settingsURL(claudeConfigDir: settings.claudeConfigDir)
                hooksInstalled = ClaudeHookInstaller.isInstalled(settingsURL: url, verifyExecutable: true)
            } else {
                hooksInstalled = false
            }

            return AgentIntegrationSnapshot(
                agentKind: kind,
                displayTitle: displayTitle(for: kind),
                cliName: cliName,
                mechanism: mechanism(for: kind),
                cliExecutablePath: cliLocator(cliName),
                configDirectoryPath: configDir,
                configEnvVarName: configEnvVarName(for: kind),
                hooksInstalled: hooksInstalled,
                hookBinaryAvailable: hookAvailable,
                autoDiscoverEnabled: settings.autoDiscoverTranscriptPrompts
            )
        }
    }
}

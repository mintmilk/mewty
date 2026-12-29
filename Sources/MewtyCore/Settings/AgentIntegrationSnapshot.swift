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

public extension AgentIntegrationSnapshot {
    /// Inspects all supported coding agents for Settings -> Agents without spawning subprocesses
    /// or modifying any external agent configuration.
    static func inspectAll(
        settings: MewtySettingsValues,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        checkDirectoryExists: Bool = true,
        cliLocator: (String) -> String? = { CLIBinaryLocator.locateCLI(named: $0) }
    ) -> [AgentIntegrationSnapshot] {
        let fm = FileManager.default
        return AgentKind.codingAgents.compactMap { kind in
            guard let descriptor = kind.descriptor, let cliName = kind.cliName else { return nil }
            let configDir = descriptor.directory(
                settings: settings,
                environment: environment,
                homeDirectory: homeDirectory
            ).path
            let dirExists: Bool
            if checkDirectoryExists {
                var isDir: ObjCBool = false
                dirExists = fm.fileExists(atPath: configDir, isDirectory: &isDir) && isDir.boolValue
            } else {
                dirExists = true
            }

            return AgentIntegrationSnapshot(
                agentKind: kind,
                displayTitle: descriptor.title,
                cliName: cliName,
                cliExecutablePath: cliLocator(cliName),
                configDirectoryPath: configDir,
                configDirectoryExists: dirExists,
                autoDiscoverEnabled: settings.autoDiscoverTranscriptPrompts
            )
        }
    }
}

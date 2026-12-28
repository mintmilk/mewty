import AppKit
import Darwin
import Foundation
import GhosttyTerminal

/// Abstraction over a tab session so `TabStore` can be unit-tested without spawning real PTYs.
@MainActor
public protocol TabSessionProviding: AnyObject, Identifiable where ID == UUID {
    var id: UUID { get }
    var workingDirectory: String { get }
    var resolvedWorkingDirectory: String { get }
    var agentKind: AgentKind { get }
    var status: AgentStatus { get }
    var displayTitle: String { get }
    var subagents: [SubagentNode] { get }
    var isSubagentTreeExpanded: Bool { get set }
    var hasExited: Bool { get }
    var onChange: ((any TabSessionProviding) -> Void)? { get set }
    var onExited: ((any TabSessionProviding) -> Void)? { get set }
    func terminate()
}

/// Owns one `WispTerminalView` (`libghostty` `.exec` surface) and its lifecycle/delegate state.
@MainActor
public final class TerminalSession: NSObject, TabSessionProviding {
    public let id: UUID
    public let terminalView: WispTerminalView

    public private(set) var workingDirectory: String
    public private(set) var agentKind: AgentKind
    public private(set) var status: AgentStatus
    public private(set) var oscTitle: String?
    public private(set) var subagents: [SubagentNode] = []
    public var isSubagentTreeExpanded: Bool = true
    public private(set) var hasExited: Bool = false

    public var onChange: ((any TabSessionProviding) -> Void)?
    public var onExited: ((any TabSessionProviding) -> Void)?

    private var titleOverride: String?
    private var reportedWorkingDirectory: String?
    private var isTerminating = false

    public var foregroundPid: pid_t? {
        terminalView.foregroundPid
    }

    public var ttyName: String? {
        terminalView.ttyName
    }

    /// Authoritative CWD for inheriting into new sibling tabs:
    /// kernel `PROC_PIDVNODEPATHINFO` on foreground PID -> OSC 7 -> launch CWD -> home.
    public var resolvedWorkingDirectory: String {
        if let pid = terminalView.foregroundPid,
           let kernelCwd = Self.processWorkingDirectory(pid: pid),
           Self.isUsableDirectory(kernelCwd) {
            return kernelCwd
        }
        if let reportedWorkingDirectory, Self.isUsableDirectory(reportedWorkingDirectory) {
            return reportedWorkingDirectory
        }
        if Self.isUsableDirectory(workingDirectory) {
            return workingDirectory
        }
        return NSHomeDirectory()
    }

    /// Minimal Otty-style tab label: directory/project basename, falling back to agent or shell.
    public var displayTitle: String {
        if let titleOverride, !titleOverride.isEmpty {
            return titleOverride
        }
        let dirName = Self.shortDirectoryName(for: workingDirectory)
        if agentKind != .shell {
            return "\(dirName) · \(agentKind.displayName)"
        }
        return dirName
    }

    public init(
        id: UUID = UUID(),
        profile: TabLaunchProfile = .shell(),
        runtime: GhosttyRuntime = .shared,
        socketPath: String? = nil
    ) {
        self.id = id
        let launchCwd = Self.resolveInitialDirectory(profile.workingDirectory)
        self.workingDirectory = launchCwd
        self.agentKind = profile.agentKind
        self.status = profile.agentKind == .shell ? .idle : .running
        self.titleOverride = profile.titleOverride

        let view = WispTerminalView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        self.terminalView = view

        super.init()

        view.delegate = self
        view.configuration = TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: launchCwd,
            envVars: Self.surfaceEnvironment(tabID: id, socketPath: socketPath),
            command: Self.resolvedLaunchCommand(for: profile)
        )
        view.controller = runtime.controller
    }

    /// Host-initiated teardown (closing tab/window). Suppresses spontaneous `onExited` callback.
    public func terminate() {
        guard !hasExited, !isTerminating else { return }
        isTerminating = true
        hasExited = true
        terminalView.setSurfaceVisible(false)
        terminalView.delegate = nil
        terminalView.controller = nil
    }

    // MARK: - Helpers

    public static func surfaceEnvironment(tabID: UUID, socketPath: String?) -> [String: String] {
        var env: [String: String] = [
            "WISP_TAB_ID": tabID.uuidString,
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "TERM_PROGRAM": "Wisp",
        ]
        if let socketPath, !socketPath.isEmpty {
            env["WISP_SOCKET"] = socketPath
        }
        if ProcessInfo.processInfo.environment["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        return env
    }

    /// Returns `nil` for default login shells so Ghostty `.exec` runs the user's shell
    /// with built-in shell integration (`OSC 7` / `OSC 133` / `OSC 2`).
    /// For direct Agent launches, wraps in an interactive login shell so user PATH
    /// entries like `~/.local/bin` are available when launched from a GUI `.app`.
    public static func resolvedLaunchCommand(for profile: TabLaunchProfile) -> String? {
        guard let rawCommand = profile.command?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommand.isEmpty
        else {
            return nil
        }
        let shell = loginShellPath()
        let inner = "exec \(rawCommand)"
        return "\(shellQuote(shell)) -lic \(shellQuote(inner))"
    }

    public static func loginShellPath() -> String {
        if let pw = getpwuid(getuid()), let cShell = pw.pointee.pw_shell {
            let path = String(cString: cShell)
            if !path.isEmpty { return path }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func resolveInitialDirectory(_ candidate: String?) -> String {
        if let candidate, isUsableDirectory(candidate) {
            return candidate
        }
        return NSHomeDirectory()
    }

    private static func isUsableDirectory(_ path: String) -> Bool {
        guard !path.isEmpty, path.hasPrefix("/") else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func shortDirectoryName(for path: String) -> String {
        let home = NSHomeDirectory()
        if path == home || path == home + "/" {
            return "~"
        }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    private static func processWorkingDirectory(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard result == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return nil }
            let path = String(cString: base)
            return path.isEmpty ? nil : path
        }
    }
}

// MARK: - libghostty Surface Delegates

extension TerminalSession: TerminalSurfaceTitleDelegate {
    public func terminalDidChangeTitle(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, oscTitle != trimmed else { return }
        oscTitle = trimmed
        onChange?(self)
    }
}

extension TerminalSession: TerminalSurfacePwdDelegate {
    public func terminalDidChangeWorkingDirectory(_ path: String) {
        guard Self.isUsableDirectory(path) else { return }
        reportedWorkingDirectory = path
        if workingDirectory != path {
            workingDirectory = path
            onChange?(self)
        }
    }
}

extension TerminalSession: TerminalSurfaceCommandFinishedDelegate {
    public func terminalDidFinishCommand(exitCode _: Int?, durationNanos _: UInt64) {
        if agentKind == .shell, status != .idle {
            status = .idle
            onChange?(self)
        }
    }
}

extension TerminalSession: TerminalSurfaceCloseDelegate {
    public func terminalDidClose(processAlive _: Bool) {
        guard !isTerminating else { return }
        isTerminating = true
        hasExited = true
        onExited?(self)
    }
}

extension TerminalSession: TerminalSurfaceBellDelegate {
    public func terminalDidRingBell() {
        NSSound.beep()
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }
}

extension TerminalSession: TerminalSurfaceOpenURLDelegate {
    public func terminalDidRequestOpenURL(_ url: String, kind _: TerminalOpenURLKind) {
        guard let target = URL(string: url),
              let scheme = target.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "mailto"
        else { return }
        NSWorkspace.shared.open(target)
    }
}

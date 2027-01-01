import AppKit
import Foundation
import GhosttyTerminal
import UniformTypeIdentifiers

// What the program in the terminal says and asks for. Where the surface and its commands begin and end is
// handled next to the state it concerns, in `TerminalSession`.

extension TerminalSession: TerminalSurfaceFontSizeDelegate {
    public func terminalDidChangeFontSize(_: Float) {
        presenter?.sessionDidChangeFontSize(self)
    }
}

extension TerminalSession: TerminalSurfaceScrollbarDelegate {
    public func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        let previous = lastScrollbar
        lastScrollbar = scrollbar
        // Only treat scrollback growth/resizes as live agent output (ignore user scroll-offset drags).
        let outputDimensionsChanged = (previous == nil)
            || (scrollbar.total != previous?.total)
            || (scrollbar.len != previous?.len)
        guard outputDimensionsChanged, agentKind != .shell, !stateMachine.hasProgressOwnership else {
            return
        }
        if status == .running {
            screenMonitor.noteOutput()
            if let mode = screenMonitorModeWhileRunning {
                screenMonitor.start(afterMs: 600, mode: mode)
            }
        } else if status == .waitingInput,
                  !hasFailedRequest,
                  !stateMachine.isWaitingFromLog,
                  inferStatusFromScreen() == .running
        {
            applyScreenSignal(.running)
            screenMonitor.noteOutput()
            if let mode = screenMonitorModeWhileRunning {
                screenMonitor.start(afterMs: 600, mode: mode)
            }
        }
    }
}

extension TerminalSession: TerminalSurfaceSearchDelegate {
    public func terminalDidStartSearch(needle: String?) {
        promptController.handleSearchStarted(needle: needle)
    }

    public func terminalDidUpdateSearchTotal(_ total: Int?) {
        promptController.handleSearchTotalUpdated(
            total,
            in: terminalView,
            surface: attachedSurface,
            highlightSeconds: settings.values.promptJumpHighlightSeconds
        )
    }

    public func terminalDidUpdateSearchSelected(_: Int?) {}

    public func terminalDidEndSearch() {
        promptController.handleSearchEnded()
    }
}

extension TerminalSession: TerminalSurfaceTitleDelegate {
    public func terminalDidChangeTitle(_ title: String) {
        guard !hasExited else { return }
        guard !isForegroundStillInTrackedSSH else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard oscTitle != trimmed || (agentKind != .shell && agentTitle == nil) else { return }

        inspectForegroundAfterSignal(.titleChanged)

        // Debounce transient OSC 0/2 attention titles (e.g. Agy `⚑ 1 needs you` during fast
        // `accept-edits` auto-approvals) so instant auto-approvals never flash red or alert.
        if agentKind != .shell, !stateMachine.hasProgressOwnership {
            let preview = AgentStatusTelemetry.classifyTitle(
                trimmed,
                previouslyHadSpinner: stateMachine.authority == .titleSpinner,
                previouslyHadAttention: stateMachine.hasTitleAttention
            )
            if preview.hasAttentionMarker, status != .waitingInput, titleAttentionDebounceDuration > .zero {
                let metadataChanged = stateMachine.applyTitleMetadataOnly(
                    trimmed,
                    allowShellProgramsToSetTitle: settings.values.allowProgramsToSetTitle
                )
                scheduleDeferredTitleAttention()
                if metadataChanged {
                    onChange?(self)
                }
                return
            }
            if !preview.hasAttentionMarker {
                cancelPendingTitleAttention()
            }
        } else {
            cancelPendingTitleAttention()
        }

        let wasWaitingFromTitle = (status == .waitingInput && stateMachine.hasTitleAttention)
        let outcome = stateMachine.applyTitle(
            trimmed,
            allowShellProgramsToSetTitle: settings.values.allowProgramsToSetTitle,
            context: attention,
            suppressCompletion: hasActiveBackgroundWork
        )
        handleTransitionOutcome(outcome, notifyChange: true)

        if wasWaitingFromTitle && status != .waitingInput && !stateMachine.hasProgressOwnership {
            if status == .running {
                if let mode = screenMonitorModeWhileRunning {
                    screenMonitor.start(afterMs: 900, mode: mode)
                }
            } else {
                screenMonitor.start(afterMs: 180, mode: .quickProbe)
            }
        }
    }
}

extension TerminalSession: TerminalSurfacePwdDelegate {
    public func terminalDidChangeWorkingDirectory(_ path: String) {
        guard !hasExited else { return }
        guard !isForegroundStillInTrackedSSH else { return }
        guard TerminalLaunchConfiguration.isUsableDirectory(path) else { return }
        if location.report(path) {
            onChange?(self)
        }
        if trackedAgentPID == nil {
            scheduleForegroundInspection(.directoryChanged)
        }
    }
}

extension TerminalSession: TerminalSurfaceBellDelegate {
    public func terminalDidRingBell() {
        guard !hasExited else { return }

        if agentKind != .shell {
            guard status != .waitingInput, !hasFailedRequest else { return }
            if !stateMachine.hasProgressOwnership, let inferred = inferStatusFromScreen() {
                if inferred == .running {
                    // Actively working screen: do not falsely force red on a stray bell.
                    if status == .running, let mode = screenMonitorModeWhileRunning {
                        screenMonitor.start(afterMs: 600, mode: mode)
                    }
                    return
                }
                if inferred == .idle {
                    // A bell is not a dismissal. Let the monitor confirm an idle screen.
                    if status == .running, let mode = screenMonitorModeWhileRunning {
                        screenMonitor.start(afterMs: 0, mode: mode)
                    }
                    return
                }
                if inferred == .waitingInput {
                    applyTelemetry(.waitingInput, from: .inferred, notification: "Waiting for input")
                    return
                }
            }

            if !stateMachine.hasProgressOwnership && status == .running {
                if applyTelemetry(
                    .waitingInput,
                    from: .inferred,
                    notification: "Attention requested"
                ) {
                    return
                }
            }
        }

        alerts.ringBell()
    }
}

extension TerminalSession: TerminalSurfaceDesktopNotificationDelegate {
    public func terminalDidRequestDesktopNotification(title: String, body: String) {
        guard !hasExited else { return }
        let summary = [title, body]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
        guard !summary.isEmpty else { return }

        if trackedAgentPID == nil {
            scheduleForegroundInspection(.notificationReceived)
        }

        let outcome = stateMachine.applyDesktopNotification(
            title: title,
            body: body,
            summary: summary,
            context: attention
        )
        handleTransitionOutcome(outcome, notifyChange: true)
    }
}

extension TerminalSession: TerminalSurfaceClipboardConfirmationDelegate {
    public func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        guard !hasExited, let presenter else {
            request.respond(allow: false)
            return
        }
        presenter.session(self, requestClipboardConfirmation: request)
    }
}

extension TerminalSession: TerminalSurfaceOpenURLHandlingDelegate {
    public func terminalShouldHandleOpenURL(_ url: String, kind _: TerminalOpenURLKind) -> Bool {
        guard !hasExited else { return true }
        guard let target = TerminalLinkOpener.resolve(url) else {
            // Explicitly consume disallowed schemes (`javascript:`, `data:`, etc.),
            // remote `file://` hosts, and nonexistent local paths so Ghostty does not fall back.
            return true
        }
        guard let presenter else {
            return false
        }
        presenter.session(self, openExternalURL: target)
        return true
    }
}

/// Validates, normalizes, and opens terminal-clicked links (`http`, `https`, `mailto`,
/// and existing local `file://` links such as Agy's `file:///path/to/file.swift#L10-L20`).
enum TerminalLinkOpener {
    struct FileLineLocation: Equatable, Sendable {
        let line: Int
        let column: Int?
    }

    private static let allowedWebSchemes: Set<String> = ["http", "https", "mailto"]

    /// Extensions revealed in Finder rather than executed/launched from terminal output.
    private static let revealOnlyExtensions: Set<String> = [
        "app", "command", "tool", "pkg", "mpkg", "dmg",
        "workflow", "action", "scpt", "applescript",
    ]

    /// Editors supporting `<scheme>://file<path>:<line>[:<col>]` line-jump URLs when they are
    /// already macOS's default application for the clicked file.
    private static let editorLineURLSchemes: [String: String] = [
        "com.microsoft.VSCode": "vscode",
        "com.microsoft.VSCodeInsiders": "vscode-insiders",
        "com.todesktop.230313mzl4w4u92": "cursor",
        "com.exafunction.windsurf": "windsurf",
        "com.google.antigravity": "antigravity",
        "dev.zed.Zed": "zed",
        "dev.zed.Zed-Preview": "zed",
    ]

    static func resolve(
        _ rawURL: String,
        localHostName: String = ProcessInfo.processInfo.hostName,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let target = URL(string: trimmed),
              let scheme = target.scheme?.lowercased()
        else { return nil }

        if allowedWebSchemes.contains(scheme) {
            return target
        }

        guard scheme == "file" else { return nil }
        return resolveLocalFileURL(target, localHostName: localHostName, fileExists: fileExists)
    }

    private static func resolveLocalFileURL(
        _ url: URL,
        localHostName: String,
        fileExists: (String) -> Bool
    ) -> URL? {
        guard isLocalHost(url.host, localHostName: localHostName) else { return nil }

        let rawPath = url.path
        guard !rawPath.isEmpty, rawPath.hasPrefix("/") else { return nil }

        var resolvedPath = rawPath
        var location = parseLineFragment(url.fragment)

        if !fileExists(resolvedPath) {
            if let stripped = stripPathLineSuffix(resolvedPath), fileExists(stripped.path) {
                resolvedPath = stripped.path
                if location == nil {
                    location = stripped.location
                }
            } else {
                return nil
            }
        }

        let cleanURL = URL(fileURLWithPath: resolvedPath).standardizedFileURL
        guard let location else { return cleanURL }

        var components = URLComponents(url: cleanURL, resolvingAgainstBaseURL: false)
        components?.fragment = location.column.map { "L\(location.line)C\($0)" } ?? "L\(location.line)"
        return components?.url ?? cleanURL
    }

    static func isLocalHost(_ host: String?, localHostName: String) -> Bool {
        guard let host, !host.isEmpty else { return true }
        let normalizedHost = stripLocalDomainSuffix(host.lowercased())
        if normalizedHost == "localhost" { return true }
        let normalizedLocal = stripLocalDomainSuffix(localHostName.lowercased())
        return !normalizedLocal.isEmpty && normalizedHost == normalizedLocal
    }

    private static func stripLocalDomainSuffix(_ host: String) -> String {
        host.hasSuffix(".local") ? String(host.dropLast(".local".count)) : host
    }

    /// Parses `#L123`, `#L123-L145`, `#L123C5`, `#L123:5`, `#123`, `#123:5`.
    static func parseLineFragment(_ fragment: String?) -> FileLineLocation? {
        guard let fragment, !fragment.isEmpty else { return nil }
        guard let match = fragment.wholeMatch(of: #/^[Ll]?(\d+)(?:[Cc:](\d+))?(?:-[Ll]?\d+(?:[Cc:]\d+)?)?$/#),
              let line = Int(match.1), line > 0
        else { return nil }
        let col = match.2.flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        return FileLineLocation(line: line, column: col)
    }

    /// Strips a trailing `:line` or `:line:col` suffix from a filesystem path.
    static func stripPathLineSuffix(_ path: String) -> (path: String, location: FileLineLocation)? {
        guard let match = path.wholeMatch(of: #/^(.+?):(\d+)(?::(\d+))?$/#),
              let line = Int(match.2), line > 0
        else { return nil }
        let basePath = String(match.1)
        guard !basePath.isEmpty else { return nil }
        let col = match.3.flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        return (basePath, FileLineLocation(line: line, column: col))
    }

    static func editorLineURL(
        for fileURL: URL,
        location: FileLineLocation,
        defaultAppBundleID: String?
    ) -> URL? {
        guard let bundleID = defaultAppBundleID,
              let scheme = editorLineURLSchemes[bundleID]
        else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "file"
        let suffix = location.column.map { ":\(location.line):\($0)" } ?? ":\(location.line)"
        components.path = fileURL.path + suffix
        return components.url
    }

    static func shouldRevealInFinder(_ fileURL: URL) -> Bool {
        if revealOnlyExtensions.contains(fileURL.pathExtension.lowercased()) {
            return true
        }
        let values = try? fileURL.resourceValues(forKeys: [.isApplicationKey, .isDirectoryKey, .contentTypeKey])
        if values?.isApplication == true {
            return true
        }
        if values?.isDirectory != true,
           let type = values?.contentType,
           type.conforms(to: .unixExecutable)
        {
            return true
        }
        return false
    }

    @MainActor
    static func open(_ url: URL) {
        guard url.isFileURL else {
            NSWorkspace.shared.open(url)
            return
        }

        let cleanFileURL = URL(fileURLWithPath: url.path)
        if shouldRevealInFinder(cleanFileURL) {
            NSWorkspace.shared.activateFileViewerSelecting([cleanFileURL])
            return
        }

        if let location = parseLineFragment(url.fragment),
           let appURL = NSWorkspace.shared.urlForApplication(toOpen: cleanFileURL),
           let bundleID = Bundle(url: appURL)?.bundleIdentifier,
           let editorURL = editorLineURL(for: cleanFileURL, location: location, defaultAppBundleID: bundleID),
           NSWorkspace.shared.open(editorURL)
        {
            return
        }

        NSWorkspace.shared.open(cleanFileURL)
    }
}

extension TerminalScrollbar {
    /// The first row of the part of the scrollback that a program can still draw on.
    var viewportStartRow: Int {
        total > len ? Int(total - len) : 0
    }

    /// The row to return to for a prompt that is being sent now, a little above the input.
    var promptAnchorRow: UInt? {
        guard total > 0 else { return nil }
        return total > len ? UInt(total - min(len, 10)) : 0
    }
}

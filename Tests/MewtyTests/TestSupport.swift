import AppKit
import Darwin
import Foundation
import GhosttyTerminal
@testable import MewtyCore

/// The prompts an agent's log adapter finds in some lines of a log.
func prompts(in log: String, of agentKind: AgentKind) -> [PromptHistoryEntry] {
    guard let parser = AgentLogAdapterRegistry.adapter(for: agentKind)?.makeSessionParser(mainTranscriptPath: "/logs/session.jsonl")
    else { return [] }
    return log.split(separator: "\n").flatMap { line in
        parser.parseMainTranscriptLine(String(line), extractPrompts: true).compactMap { event in
            if case let .userPrompt(prompt) = event { prompt } else { nil }
        }
    }
}

/// A tab without a terminal. Everything about it can be set.
@MainActor
final class StubSession: TabSessionProviding {
    let id = UUID()
    var workingDirectory: String
    var resolvedWorkingDirectory: String
    var projectName: String
    var gitBranch: String? = "main"
    var agentKind: AgentKind
    var status: AgentStatus
    var baseTitle: String
    var customTitle: String?
    var agentTitle: String?
    var ttyName: String?
    var foregroundPID: pid_t?
    var trackedAgentPID: pid_t?
    var sessionID: String?
    var transcriptPath: String?
    var promptHistory: [PromptHistoryEntry] = []
    var latestNotification: String?
    var hasUnreadNotification = false
    var hasCompletedTurn = false
    var isTabSelected = false
    var subagents: [SubagentNode] = []
    var isSubagentTreeExpanded = true
    var hasExited = false
    var onChange: ((any TabSessionProviding) -> Void)?
    var onExited: ((any TabSessionProviding) -> Void)?

    private(set) var terminateCallCount = 0
    private(set) var jumpedPromptIDs: [String] = []
    private(set) var jumpedSubagentIDs: [String] = []

    var displayTitle: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if agentKind != .shell, let agentTitle, !agentTitle.isEmpty { return agentTitle }
        return baseTitle
    }

    init(profile: TabLaunchProfile = .shell()) {
        let directory = profile.workingDirectory ?? "/tmp/project"
        workingDirectory = directory
        resolvedWorkingDirectory = directory
        projectName = (directory as NSString).lastPathComponent
        agentKind = profile.agentKind
        status = profile.agentKind == .shell ? .idle : .running
        baseTitle = profile.agentKind == .shell ? projectName : "\(projectName) · \(profile.agentKind.displayName)"
        customTitle = profile.titleOverride
    }

    func setCustomTitle(_ title: String?) {
        customTitle = title
        onChange?(self)
    }

    func markNotificationsRead() {
        hasUnreadNotification = false
    }

    func jumpToPrompt(id: String) -> Bool {
        jumpedPromptIDs.append(id)
        return promptHistory.contains { $0.id == id }
    }

    func jumpToSubagent(id: String) -> Bool {
        jumpedSubagentIDs.append(id)
        return subagents.contains { $0.id == id }
    }

    func currentProcessTree() -> [ProcessDescriptor] { [] }

    func terminate() {
        terminateCallCount += 1
        hasExited = true
    }

    func simulateSpontaneousExit() {
        hasExited = true
        onExited?(self)
    }
}

/// Records what a session asks its presenter for.
@MainActor
final class PresenterSpy: TerminalSessionPresenter {
    private(set) var notifications: [AgentNotificationPayload] = []
    private(set) var clearCount = 0

    func session(_: TerminalSession, requestClipboardConfirmation request: TerminalClipboardConfirmationRequest) {
        request.respond(allow: false)
    }

    func session(_: TerminalSession, openExternalURL _: URL) {}

    func session(_: TerminalSession, didEmitNotification payload: AgentNotificationPayload) {
        notifications.append(payload)
    }

    func sessionDidClearNotifications(_: TerminalSession) {
        clearCount += 1
    }
}

/// Puts the pointer somewhere in a window as far as hovering is concerned.
@MainActor
enum TestCursor {
    private static var states: [ObjectIdentifier: (pointInWindow: NSPoint, isKeyWindow: Bool)] = [:]
    private static let real: (NSWindow) -> (pointInWindow: NSPoint, isKeyWindow: Bool) = {
        let real = HoverTrackingView.cursorState
        HoverTrackingView.cursorState = { states[ObjectIdentifier($0)] ?? real($0) }
        return real
    }()

    static func set(pointInWindow: NSPoint, isKeyWindow: Bool = true, for window: NSWindow) {
        _ = real
        states[ObjectIdentifier(window)] = (pointInWindow, isKeyWindow)
    }

    static func clear(for window: NSWindow) {
        states[ObjectIdentifier(window)] = nil
    }
}

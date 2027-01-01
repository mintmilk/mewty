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
        parser.parseMainTranscriptLine(String(line)).compactMap { event in
            if case let .userPrompt(prompt) = event { prompt } else { nil }
        }
    }
}

/// Makes an empty directory, which the test removes when it is done.
func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("mewty-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Every view of a type inside another one, including itself.
@MainActor
func views<View: NSView>(of type: View.Type, in root: NSView) -> [View] {
    ((root as? View).map { [$0] } ?? []) + root.subviews.flatMap { views(of: type, in: $0) }
}

/// The text of every label inside a view.
@MainActor
func labels(in root: NSView) -> [String] {
    views(of: NSTextField.self, in: root).map(\.stringValue)
}

/// Types into a field as if by hand, without pressing Return.
@MainActor
func type(_ text: String, into field: NSTextField) {
    field.window?.makeFirstResponder(field)
    if let editor = field.window?.firstResponder as? NSTextView {
        editor.string = text
    } else {
        field.stringValue = text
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
    var sshConnection: SSHConnectionInfo?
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
    var activeBackgroundTasks: [BackgroundTaskInfo] = []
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
        if agentKind == .shell, let sshConnection { return sshConnection.host }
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

    @discardableResult
    func markNotificationsRead(notify: Bool) -> Bool {
        let changed = hasUnreadNotification || subagents.contains(where: \.hasUnseenError)
        hasUnreadNotification = false
        for i in subagents.indices where subagents[i].state == .failed(seen: false) {
            subagents[i].state = .failed(seen: true)
        }
        if changed && notify { onChange?(self) }
        return changed
    }

    func jumpToPrompt(id: String) -> Bool {
        jumpedPromptIDs.append(id)
        return promptHistory.contains { $0.id == id }
    }

    func jumpToSubagent(id: String) -> Bool {
        jumpedSubagentIDs.append(id)
        return subagents.contains { $0.id == id }
    }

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
    var isTerminalWindowFocused = true
    private(set) var notifications: [AgentNotificationPayload] = []
    private(set) var openedURLs: [URL] = []
    private(set) var clearMainCount = 0
    private(set) var clearCount = 0
    private(set) var clearedSubagentIDs: [String] = []

    func session(_: TerminalSession, requestClipboardConfirmation request: TerminalClipboardConfirmationRequest) {
        request.respond(allow: false)
    }

    func session(_: TerminalSession, openExternalURL url: URL) {
        openedURLs.append(url)
    }

    func session(_: TerminalSession, didEmitNotification payload: AgentNotificationPayload) {
        notifications.append(payload)
    }

    func sessionDidClearMainNotification(_: TerminalSession) {
        clearMainCount += 1
    }

    func sessionDidClearNotifications(_: TerminalSession) {
        clearCount += 1
    }

    func session(_: TerminalSession, didClearSubagentNotification subagentID: String) {
        clearedSubagentIDs.append(subagentID)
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

/// Keeps its values in memory. A named suite would leave an empty file in `~/Library/Preferences`.
final class MemoryDefaults: UserDefaults {
    private nonisolated(unsafe) var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
}

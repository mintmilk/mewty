import Foundation
import GhosttyTerminal

/// Pure, syscall-free classifier translating native terminal telemetry
/// (OSC 9;4 progress reports, OSC 0/2 window titles, OSC 9/777 notifications,
/// and visible TUI screen tails) into Mewty's 3-state `AgentStatus`.
///
/// Used both for zero-hook coding agents (Claude Code, Agy, Pi, Codex) and
/// for deterministic simulation tests without modifying external agent configs.
public enum AgentStatusTelemetry {
    /// Braille and Unicode spinner glyphs emitted by coding agents while actively working.
    private static let spinnerScalars: Set<Unicode.Scalar> = {
        let glyphs = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⠁⠂⠄⡀⢀⠠⠐⠈⣾⣽⣻⢿⡿⣟⣯⣷◐◓◑◒◴◷◶◵◰◳◲◱⠋⠙⠚⠞⠖⠦⠴⠲⠳⠓⏳🔄"
        return Set(glyphs.unicodeScalars)
    }()

    /// Explicit ready/idle leading markers (e.g. Claude Code's `✳` title marker).
    private static let idleTitleLeadingScalars: Set<Unicode.Scalar> = {
        let glyphs = "✳✦✓✔●○"
        return Set(glyphs.unicodeScalars)
    }()

    /// Attention / waiting-for-input leading markers in OSC titles.
    private static let attentionTitleScalars: Set<Unicode.Scalar> = {
        let glyphs = "🔔❓✋⚠⏸"
        return Set(glyphs.unicodeScalars)
    }()

    /// Generic placeholder titles emitted before a coding agent generates a task/conversation title.
    private static let genericAgentTitles: Set<String> = [
        "claude", "claude code", "claude-code",
        "codex", "codex cli", "codex-cli",
        "pi", "pi-coding-agent",
        "agy", "antigravity", "antigravity cli", "antigravity-cli",
        "zsh", "-zsh", "bash", "-bash", "fish", "-fish", "sh", "login",
    ]

    /// Strips leading spinner/status/ready glyphs from an agent-emitted OSC 0/2 title
    /// (since Mewty already renders a crisp 3-state status dot beside every tab & header title)
    /// and returns `nil` for empty or bare generic placeholder titles like `"Claude Code"`.
    public static func sanitizedAgentTitle(_ rawTitle: String, agentKind: AgentKind) -> String? {
        guard agentKind != .shell else { return nil }
        var cleaned = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Strip leading spinner, ready, attention glyphs, variation selectors, and whitespace.
        let stripSet = spinnerScalars
            .union(idleTitleLeadingScalars)
            .union(attentionTitleScalars)
        var scalars = cleaned.unicodeScalars[...]
        while let first = scalars.first {
            if stripSet.contains(first) || first.value == 0xFE0F || CharacterSet.whitespacesAndNewlines.contains(first) {
                scalars = scalars.dropFirst()
            } else {
                break
            }
        }
        cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)

        // Pi formats window titles as `π - <sessionName> - <cwd>` or `π - <cwd>`.
        if agentKind == .pi, cleaned.hasPrefix("π - ") {
            let afterPi = String(cleaned.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !afterPi.isEmpty {
                cleaned = afterPi
            }
        }

        guard !cleaned.isEmpty else { return nil }
        if genericAgentTitles.contains(cleaned.lowercased()) {
            return nil
        }
        return cleaned
    }

    // MARK: - 1. OSC 9;4 Progress Report

    public static func status(forProgressState state: TerminalProgressState) -> AgentStatus {
        switch state {
        case .indeterminate, .set:
            return .running
        case .pause, .error:
            return .waitingInput
        case .remove:
            return .idle
        }
    }

    // MARK: - 2. OSC 0/2 Window Title Classification

    public struct TitleSignal: Equatable, Sendable {
        public let status: AgentStatus?
        public let hasActiveSpinner: Bool

        public init(status: AgentStatus?, hasActiveSpinner: Bool) {
            self.status = status
            self.hasActiveSpinner = hasActiveSpinner
        }
    }

    /// Inspects an OSC 0/2 terminal title update while an agent is active.
    /// Returns `.running` for spinner titles, `.waitingInput` for attention titles,
    /// `.idle` when transitioning off an active spinner or receiving an explicit ready marker (`✳`),
    /// or `nil` if the title carries no status information (e.g. static `pi - Mewty`).
    public static func classifyTitle(
        _ rawTitle: String,
        previouslyHadSpinner: Bool
    ) -> TitleSignal {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TitleSignal(status: nil, hasActiveSpinner: previouslyHadSpinner)
        }

        let lower = trimmed.lowercased()

        // Leading spinner glyph (e.g. `⠋ Claude Code`, `⠂ Thinking...`, `⏳ Working`).
        if let firstScalar = trimmed.unicodeScalars.first, spinnerScalars.contains(firstScalar) {
            return TitleSignal(status: .running, hasActiveSpinner: true)
        }

        // Check first 4 scalars for a spinner glyph (handles e.g. `[⠋]` or `claude ⠋`).
        if trimmed.unicodeScalars.prefix(4).contains(where: { spinnerScalars.contains($0) }) {
            return TitleSignal(status: .running, hasActiveSpinner: true)
        }

        // Explicit attention / waiting-for-input glyph or phrase in title.
        if trimmed.unicodeScalars.prefix(4).contains(where: { attentionTitleScalars.contains($0) })
            || lower.contains("needs input")
            || lower.contains("waiting for input")
            || lower.contains("waiting for approval")
            || lower.contains("approval required")
            || lower.contains("permission required")
        {
            return TitleSignal(status: .waitingInput, hasActiveSpinner: false)
        }

        // Explicit ready/idle leading marker (e.g. Claude Code's `✳ Claude Code` / `✳ Fix bug`).
        if let firstScalar = trimmed.unicodeScalars.first, idleTitleLeadingScalars.contains(firstScalar) {
            return TitleSignal(status: .idle, hasActiveSpinner: false)
        }

        // Explicit working keywords in status titles.
        if lower.hasPrefix("working")
            || lower.hasPrefix("thinking")
            || lower.hasPrefix("running ")
            || lower.contains("· working")
            || lower.contains("· thinking")
        {
            return TitleSignal(status: .running, hasActiveSpinner: true)
        }

        // Transitioning from an active spinner title back to a plain static title means idle!
        if previouslyHadSpinner {
            return TitleSignal(status: .idle, hasActiveSpinner: false)
        }

        return TitleSignal(status: nil, hasActiveSpinner: false)
    }

    // MARK: - 3. OSC 9 / OSC 777 Desktop Notification Classification

    public static func classifyNotification(title: String, body: String) -> AgentStatus {
        let combined = "\(title) \(body)".lowercased()

        let waitingKeywords = [
            "permission", "approve", "approval", "allow", "confirm", "confirmation",
            "waiting", "needs input", "need your input", "input required",
            "question", "elicitation", "choose", "select", "prompt", "action required",
            "paused", "blocked", "error", "failed",
        ]
        if waitingKeywords.contains(where: { combined.contains($0) }) {
            return .waitingInput
        }

        let idleKeywords = [
            "completed", "complete", "finished", "done", "ready", "idle",
            "turn ended", "turn complete", "task complete",
        ]
        if idleKeywords.contains(where: { combined.contains($0) }) {
            return .idle
        }

        // Uncategorized desktop notification from an agent defaults to needing attention.
        return .waitingInput
    }

    // MARK: - 4. Visible Terminal Screen Tail Classification (Fallback without Hooks / OSC 9;4)

    /// Classifies the bottom lines of an active Coding Agent's visible terminal screen
    /// when neither Hooks nor OSC 9;4 own the session state.
    ///
    /// Priority order:
    /// 1. Explicit permission / approval / trust / interactive choice prompts -> `.waitingInput`
    /// 2. Explicit active working / thinking / interruptible turn cues -> `.running`
    /// 3. Clean idle prompt without working cues -> `.idle`
    /// 4. Ambiguous screen -> `nil` (preserve current status)
    public static func classifyScreenTail(_ screenTail: String, agentKind: AgentKind) -> AgentStatus? {
        guard agentKind != .shell else { return nil }

        let lines = screenTail
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return nil }

        let recentLines = Array(lines.suffix(16))
        let joinedLower = recentLines.joined(separator: "\n").lowercased()

        // 1. Waiting for user approval / permission / folder trust / interactive choice.
        if matchesWaitingForInputPrompt(recentLines: recentLines, joinedLower: joinedLower) {
            return .waitingInput
        }

        // 2. Actively working / thinking / executing tools.
        if matchesWorkingCue(recentLines: recentLines, joinedLower: joinedLower) {
            return .running
        }

        // 3. Clean idle prompt visible at bottom of TUI.
        if matchesIdlePrompt(recentLines: recentLines, joinedLower: joinedLower) {
            return .idle
        }

        return nil
    }

    /// Returns `true` if the user's submitted command inside an agent TUI exits the agent
    /// (e.g. `/exit`, `/quit`, `exit`, `quit`) rather than starting a model turn.
    public static func isExitCommand(_ input: String) -> Bool {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "/exit"
            || normalized == "/quit"
            || normalized == "exit"
            || normalized == "quit"
            || normalized == ":q"
    }

    // MARK: - Private Screen Heuristics

    private static func matchesWaitingForInputPrompt(recentLines: [String], joinedLower: String) -> Bool {
        let strongWaitingPhrases = [
            "do you want to proceed",
            "do you want to allow",
            "do you want to run",
            "do you want to make this edit",
            "do you want to create",
            "do you want to delete",
            "do you trust the files in this folder",
            "trust this folder",
            "yes, allow",
            "allow once",
            "allow for this session",
            "allow always",
            "always allow",
            "approve this",
            "approve command",
            "approve tool",
            "requires approval",
            "permission requested",
            "waiting for confirmation",
            "waiting for your input",
            "waiting for input",
            "esc to cancel",
            "enter to confirm",
            "enter to select",
            "press y to",
            "[y/n]",
            "(y/n)",
            "[yes/no]",
        ]
        if strongWaitingPhrases.contains(where: { joinedLower.contains($0) }) {
            return true
        }

        // Numbered interactive selector list (e.g. `❯ 1. Yes` / `1. Allow` + `2. No` / `Deny`).
        let hasYesOption = recentLines.contains { line in
            let l = line.lowercased()
            return (l.contains("1.") || l.hasPrefix("❯") || l.hasPrefix("›"))
                && (l.contains("yes") || l.contains("allow") || l.contains("approve") || l.contains("accept"))
        }
        let hasNoOption = recentLines.contains { line in
            let l = line.lowercased()
            return (l.contains("2.") || l.contains("3."))
                && (l.contains("no") || l.contains("deny") || l.contains("reject") || l.contains("cancel"))
        }
        return hasYesOption && hasNoOption
    }

    private static func matchesWorkingCue(recentLines: [String], joinedLower: String) -> Bool {
        let workingFooterPhrases = [
            "esc to interrupt",
            "escape to interrupt",
            "ctrl+c to interrupt",
            "ctrl+c to cancel",
            "ctrl-c to interrupt",
            "ctrl-c to cancel",
            "press esc to stop",
            "press esc to cancel",
            "working...",
            "working…",
            "thinking...",
            "thinking…",
            "generating...",
            "generating…",
            "streaming...",
            "streaming…",
            "compacting...",
            "compacting…",
            "planning...",
            "planning…",
            "running tool",
            "executing tool",
            "tool running",
        ]
        if workingFooterPhrases.contains(where: { joinedLower.contains($0) }) {
            return true
        }

        // Active braille/unicode spinner glyph at start of any of the bottom 8 lines.
        for line in recentLines.suffix(8) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "│┃ "))
            if let first = trimmed.unicodeScalars.first, spinnerScalars.contains(first) {
                return true
            }
            // Claude Code / Agy animated activity lines with elapsed timer, e.g. `✻ Crafting… (12s · ...)`
            if let first = trimmed.unicodeScalars.first,
               "✢✶✻✽✳·".unicodeScalars.contains(first),
               (trimmed.contains("…") || trimmed.contains("..."))
            {
                return true
            }
        }
        return false
    }

    private static func matchesIdlePrompt(recentLines: [String], joinedLower: String) -> Bool {
        // Explicit idle hint lines rendered by Claude / Agy / Pi / Codex input bars.
        let idleFooterHints = [
            "? for shortcuts",
            "for shortcuts",
            "send a message",
            "ask anything",
            "type a message",
            "type your message",
            "try \"",
            "shift+tab to cycle",
            "ctrl+c to exit",
            "ctrl+d to exit",
        ]
        if idleFooterHints.contains(where: { joinedLower.contains($0) }) {
            return true
        }

        // Visible prompt chevron near the bottom of the screen (`❯`, `›`, `> `).
        for line in recentLines.suffix(6) {
            let stripped = line.trimmingCharacters(in: CharacterSet(charactersIn: "─━═┄┈┌┐└┘├┤┬┴┼╭╮╰╯│┃ "))
            if stripped == "❯" || stripped == "›" || stripped == ">"
                || stripped.hasPrefix("❯ ")
                || stripped.hasPrefix("› ")
                || stripped.hasPrefix("> ")
            {
                return true
            }
        }
        return false
    }
}

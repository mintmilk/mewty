import Foundation
import GhosttyTerminal

/// Pure, syscall-free classifier translating native terminal telemetry
/// (OSC 9;4 progress reports, OSC 0/2 window titles, OSC 9/777 notifications,
/// and visible TUI screen tails) into Mewty's 3-state `AgentStatus`.
///
/// Used across all supported coding agents (Claude Code, Agy, Pi) and
/// for deterministic simulation tests without modifying external agent configs.
public enum AgentStatusTelemetry {
    /// Braille and Unicode spinner glyphs emitted by coding agents while actively working.
    private static let spinnerScalars: Set<Unicode.Scalar> = {
        let glyphs = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⠁⠂⠄⡀⢀⠠⠐⠈⣾⣽⣻⢿⡿⣟⣯⣷◐◓◑◒◴◷◶◵◰◳◲◱⠚⠞⠖⠲⠳⠓⏳🔄"
        return Set(glyphs.unicodeScalars)
    }()

    /// Explicit ready/idle leading markers (e.g. Claude Code's `✳` title marker).
    private static let idleTitleLeadingScalars: Set<Unicode.Scalar> = {
        Set("✳✦✓✔●○".unicodeScalars)
    }()

    /// Attention / waiting-for-input leading markers in OSC titles.
    private static let attentionTitleScalars: Set<Unicode.Scalar> = {
        Set("🔔❓✋⚠⏸⚑".unicodeScalars)
    }()

    /// Combined prefix scalars stripped from sanitized OSC window titles.
    private static let titleStripScalars: Set<Unicode.Scalar> = {
        spinnerScalars
            .union(idleTitleLeadingScalars)
            .union(attentionTitleScalars)
    }()

    /// Activity pulse glyphs used by Claude Code / Agy animated status lines (`✻ Crafting…`).
    /// Deliberately excludes `"·"` so static breadcrumb / status-bar lines (`· ~/path/…`)
    /// are never locked into `.running`.
    private static let activityPulseScalars: Set<Unicode.Scalar> = {
        Set("✢✶✻✽✳".unicodeScalars)
    }()

    /// Claude Code's effort hint (`◐ medium · /effort`), shown while it waits for the first prompt.
    /// The other levels have symbols of their own, but this one is also a spinner frame.
    private static let effortHintLead = "◐ medium"

    /// Generic placeholder titles emitted before a coding agent generates a task/conversation title.
    private static let genericAgentTitles: Set<String> = {
        var titles: Set<String> = ["login"]
        for name in AgentKind.codingAgents.flatMap({ $0.descriptor?.names ?? [] }) {
            titles.insert(name)
            titles.insert(name.replacingOccurrences(of: "-", with: " "))
        }
        for shell in AgentClassifier.knownShells {
            titles.insert(shell)
            titles.insert("-\(shell)")
        }
        return titles
    }()

    private static let attentionTitlePhrases: [String] = [
        "needs input",
        "waiting for input",
        "waiting for approval",
        "approval required",
        "permission required",
    ]

    /// Explicit bracketed / separator status markers in window titles (never generic prose prefixes).
    private static let workingTitleMarkers: [String] = [
        "[working]",
        "[thinking]",
        "[running]",
        "· working",
        "· thinking",
        "· running",
    ]

    /// Unambiguous permission / approval / interactive input notification phrases.
    private static let strongWaitingNotificationPhrases: [String] = [
        "permission", "approve", "approval", "confirmation",
        "waiting for", "needs input", "need your input", "input required",
        "elicitation", "action required", "allow once", "allow always",
        "confirm to", "requires confirmation",
    ]

    /// Phrases announcing that a turn ended.
    private static let idleNotificationPhrases: [String] = [
        "turn complete", "turn ended", "task complete", "task finished",
        "completed", "complete", "finished", "done", "ready", "idle",
    ]

    private static let strongWaitingScreenPhrases: [String] = [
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
        "enter to confirm",
        "enter to select",
        "press y to",
        "[y/n]",
        "(y/n)",
        "[yes/no]",
    ]

    private static let yesOptionWords: [String] = ["yes", "allow", "approve", "accept"]
    private static let noOptionWords: [String] = ["no", "deny", "reject", "cancel"]

    private static let workingFooterPhrases: [String] = [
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

    private static let idleFooterHints: [String] = [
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

    private static let exitCommands: Set<String> = [
        "/exit", "/quit", "exit", "quit", ":q",
    ]

    /// Strips leading spinner/status/ready glyphs from an agent-emitted OSC 0/2 title
    /// (since Mewty already renders a crisp 3-state status dot beside every tab & header title)
    /// and returns `nil` for empty or bare generic placeholder titles like `"Claude Code"`.
    public static func sanitizedAgentTitle(_ rawTitle: String, agentKind: AgentKind) -> String? {
        guard agentKind != .shell else { return nil }
        var cleaned = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        var scalars = cleaned.unicodeScalars[...]
        while let first = scalars.first {
            if titleStripScalars.contains(first)
                || first.value == 0xFE0F
                || CharacterSet.whitespacesAndNewlines.contains(first)
            {
                scalars = scalars.dropFirst()
            } else {
                break
            }
        }
        cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)

        // Agy waits with `⚑ 1 needs you · Antigravity CLI · <title>`.
        cleaned = cleaned.replacing(/^\d+ needs? you ·\s/, with: "")

        // Strip redundant leading agent-name prefixes (e.g. `π - <title>`, `agy · <title>`,
        // `Antigravity - <title>`, `Claude Code - <title>`) since line 1 already identifies the agent.
        cleaned = stripAgentTitlePrefix(cleaned, agentKind: agentKind)

        guard !cleaned.isEmpty else { return nil }
        if genericAgentTitles.contains(cleaned.lowercased()) {
            return nil
        }
        return cleaned
    }

    private static func stripAgentTitlePrefix(_ title: String, agentKind: AgentKind) -> String {
        let prefixes = agentKind.descriptor?.windowTitlePrefixes ?? []
        let lower = title.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let start = title.index(title.startIndex, offsetBy: prefix.count)
            let remainder = String(title[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty {
                return remainder
            }
        }
        return title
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
        public let hasAttentionMarker: Bool
        public let clearedAttention: Bool

        public init(
            status: AgentStatus?,
            hasActiveSpinner: Bool,
            hasAttentionMarker: Bool = false,
            clearedAttention: Bool = false
        ) {
            self.status = status
            self.hasActiveSpinner = hasActiveSpinner
            self.hasAttentionMarker = hasAttentionMarker
            self.clearedAttention = clearedAttention
        }
    }

    /// Inspects an OSC 0/2 terminal title update while an agent is active.
    /// Returns `.running` for spinner glyphs or explicit status markers, `.waitingInput` for
    /// attention titles, `.idle` when transitioning off an active spinner or receiving an
    /// explicit ready marker (`✳`), `clearedAttention: true` when transitioning off an attention
    /// title (such as Agy's `⚑ 1 needs you`) back to a plain title, or `nil` if the title carries
    /// no status information.
    public static func classifyTitle(
        _ rawTitle: String,
        previouslyHadSpinner: Bool,
        previouslyHadAttention: Bool = false
    ) -> TitleSignal {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TitleSignal(
                status: nil,
                hasActiveSpinner: previouslyHadSpinner,
                hasAttentionMarker: previouslyHadAttention
            )
        }

        let lower = trimmed.lowercased()

        // Spinner glyph in leading or first 4 scalars (e.g. `⠋ Claude Code`, `[⠋]`).
        if trimmed.unicodeScalars.prefix(4).contains(where: { spinnerScalars.contains($0) }) {
            return TitleSignal(status: .running, hasActiveSpinner: true, clearedAttention: previouslyHadAttention)
        }

        // Explicit attention / waiting-for-input leading glyph (e.g. `🔔 Claude Code`, `⚑ 1 needs you`).
        if trimmed.unicodeScalars.prefix(4).contains(where: { attentionTitleScalars.contains($0) }) {
            return TitleSignal(status: .waitingInput, hasActiveSpinner: false, hasAttentionMarker: true)
        }

        // Explicit ready/idle leading marker (e.g. Claude Code's `✳ Claude Code` / `✳ Fix waiting for input`).
        // Checked before attention phrases so task titles mentioning "waiting for input" after `✳`
        // do not false-trigger `.waitingInput`.
        if let firstScalar = trimmed.unicodeScalars.first, idleTitleLeadingScalars.contains(firstScalar) {
            return TitleSignal(status: .idle, hasActiveSpinner: false, clearedAttention: previouslyHadAttention)
        }

        // Explicit attention / waiting-for-input phrase in title (word-boundary & negation aware).
        if attentionTitlePhrases.contains(where: {
            StringSanitizers.containsPhrase($0, inLowercased: lower, rejectNegated: true)
        }) {
            return TitleSignal(status: .waitingInput, hasActiveSpinner: false, hasAttentionMarker: true)
        }

        // Explicit bracketed / separator status markers only (do not treat generic prose titles
        // like `"Working with Swift 6"` or `"Running benchmarks"` as an active spinner).
        if workingTitleMarkers.contains(where: { lower.contains($0) }) {
            return TitleSignal(status: .running, hasActiveSpinner: true, clearedAttention: previouslyHadAttention)
        }

        // Transitioning from an active spinner title back to a plain static title means idle.
        if previouslyHadSpinner {
            return TitleSignal(status: .idle, hasActiveSpinner: false, clearedAttention: previouslyHadAttention)
        }

        // Transitioning from an attention title (e.g. Agy `⚑ 1 needs you · ...`) back to a plain
        // static title means the approval/question cleared.
        if previouslyHadAttention {
            return TitleSignal(status: nil, hasActiveSpinner: false, hasAttentionMarker: false, clearedAttention: true)
        }

        return TitleSignal(status: nil, hasActiveSpinner: false)
    }

    // MARK: - 3. OSC 9 / OSC 777 Desktop Notification Classification

    public static func classifyNotification(title: String, body: String) -> AgentStatus {
        let combined = "\(title) \(body)".lowercased()

        if strongWaitingNotificationPhrases.contains(where: {
            StringSanitizers.containsPhrase(
                $0,
                inLowercased: combined,
                rejectNegated: true,
                treatWithoutAsNegation: false
            )
        }) {
            return .waitingInput
        }

        // Anything that does not announce an end needs attention.
        let announcesEnd = idleNotificationPhrases.contains {
            StringSanitizers.containsPhrase($0, inLowercased: combined, rejectNegated: true)
        }
        return announcesEnd ? .idle : .waitingInput
    }

    // MARK: - 4. Visible Terminal Screen Tail Classification (Fallback without OSC 9;4)

    /// Classifies the bottom TUI prompt/footer zone of an active Coding Agent's visible terminal
    /// screen when OSC 9;4 does not own the session state.
    ///
    /// Anchors tightly to the bottom 8 meaningful (non-border) lines so custom 2-line status lines
    /// below the input box do not push the active working indicator out of view, while keeping
    /// assistant prose and code blocks higher up from triggering false transitions.
    public static func classifyScreenTail(_ screenTail: String, agentKind: AgentKind) -> AgentStatus? {
        guard agentKind != .shell else { return nil }

        let meaningfulLines = screenTail
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.trimmingCharacters(in: StringSanitizers.boxDrawingAndWhitespace).isEmpty }

        guard !meaningfulLines.isEmpty else { return nil }

        let bottomZone = Array(meaningfulLines.suffix(8))
        let bottomZoneLower = bottomZone.joined(separator: "\n").lowercased()

        // 1. Waiting for user approval / permission / folder trust / interactive choice.
        if matchesWaitingForInputPrompt(bottomZone: bottomZone, bottomZoneLower: bottomZoneLower) {
            return .waitingInput
        }

        // 2. Actively working / thinking / executing tools.
        if matchesWorkingCue(bottomZone: bottomZone, bottomZoneLower: bottomZoneLower) {
            return .running
        }

        // 3. Clean idle prompt visible at bottom of TUI.
        if matchesIdlePrompt(bottomZone: bottomZone, bottomZoneLower: bottomZoneLower) {
            return .idle
        }

        return nil
    }

    /// Returns `true` if the user's submitted command inside an agent TUI exits the agent
    /// (e.g. `/exit`, `/quit`, `exit`, `quit`) rather than starting a model turn.
    public static func isExitCommand(_ input: String) -> Bool {
        exitCommands.contains(input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    // MARK: - Private Screen Heuristics

    private static func matchesWaitingForInputPrompt(
        bottomZone: [String],
        bottomZoneLower: String
    ) -> Bool {
        if strongWaitingScreenPhrases.contains(where: { bottomZoneLower.contains($0) }) {
            return true
        }

        // Numbered interactive selector list anchored in the bottom TUI zone
        // (e.g. `❯ 1. Yes` / `1. Allow` + `2. No` / `3. Deny`), using strict word-boundary
        // matching so words like `"node"`, `"not"`, `"none"`, or `"cannot"` never false-match `"no"`.
        var hasYesOption = false
        var hasNoOption = false

        for line in bottomZone {
            let trimmed = stripSelectorLead(line).lowercased()
            if trimmed.hasPrefix("1.") || trimmed.hasPrefix("1)") {
                if yesOptionWords.contains(where: { StringSanitizers.containsPhrase($0, inLowercased: trimmed) }) {
                    hasYesOption = true
                }
            } else if trimmed.hasPrefix("2.") || trimmed.hasPrefix("3.")
                || trimmed.hasPrefix("2)") || trimmed.hasPrefix("3)")
            {
                if noOptionWords.contains(where: { StringSanitizers.containsPhrase($0, inLowercased: trimmed) }) {
                    hasNoOption = true
                }
            }
        }
        return hasYesOption && hasNoOption
    }

    private static func matchesWorkingCue(
        bottomZone: [String],
        bottomZoneLower: String
    ) -> Bool {
        if workingFooterPhrases.contains(where: { bottomZoneLower.contains($0) }) {
            return true
        }

        for line in bottomZone {
            // Pi draws its spinner inside the top border of the input box: `── ⠹ Working ───`.
            let trimmed = line.trimmingCharacters(in: StringSanitizers.boxDrawingAndWhitespace)
            if trimmed.hasPrefix(effortHintLead) {
                continue
            }
            if let first = trimmed.unicodeScalars.first, spinnerScalars.contains(first) {
                return true
            }
            // Claude Code / Agy animated activity lines with ellipsis, e.g. `✻ Crafting… (12s · ...)`
            if let first = trimmed.unicodeScalars.first,
               activityPulseScalars.contains(first),
               (trimmed.contains("…") || trimmed.contains("..."))
            {
                return true
            }
            // Custom elapsed-turn status lines (e.g. `Cooking 12s…`, `Cooking 1m 05s…`).
            if trimmed.lowercased().wholeMatch(of: /cooking\s+\d+[smhd][^\n]*(?:…|\.\.\.)/) != nil {
                return true
            }
        }
        return false
    }

    private static func matchesIdlePrompt(
        bottomZone: [String],
        bottomZoneLower: String
    ) -> Bool {
        if idleFooterHints.contains(where: { bottomZoneLower.contains($0) }) {
            return true
        }

        // Visible prompt chevron in the very bottom 3 meaningful lines (`❯`, `›`, or bare `>`).
        // Require `> ` strictly on the very bottom 2 lines so Markdown blockquotes in assistant prose
        // above the footer do not trigger premature idle transitions.
        let tailLines = Array(bottomZone.suffix(3))
        for (offset, line) in tailLines.enumerated() {
            let stripped = line.trimmingCharacters(in: StringSanitizers.boxDrawingAndWhitespace)
            if stripped == "❯" || stripped == "›" || stripped == ">"
                || stripped.hasPrefix("❯ ")
                || stripped.hasPrefix("› ")
            {
                return true
            }
            let isBottomTwo = (tailLines.count - offset) <= 2
            if isBottomTwo && stripped.hasPrefix("> ") && !stripped.hasPrefix("> >") {
                return true
            }
        }
        return false
    }

    private static func stripSelectorLead(_ line: String) -> String {
        var stripped = line.trimmingCharacters(in: StringSanitizers.boxDrawingAndWhitespace)
        if stripped.hasPrefix("❯") || stripped.hasPrefix("›") || stripped.hasPrefix(">") {
            stripped = String(stripped.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return stripped
    }
}

import Foundation
import GhosttyTerminal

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
        guard !hasExited,
              let target = URL(string: url),
              let scheme = target.scheme?.lowercased()
        else { return true }

        guard scheme == "http" || scheme == "https" || scheme == "mailto" else {
            // Block disallowed URL schemes (`file://`, `javascript:`, etc.) explicitly.
            return true
        }
        guard let presenter else {
            return false
        }
        presenter.session(self, openExternalURL: target)
        return true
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

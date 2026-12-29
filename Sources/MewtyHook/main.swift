import Darwin
import Foundation

/// Ultra-lightweight CLI helper (< 3ms startup, zero AppKit/GhosttyKit dependencies)
/// invoked by Coding Agent hooks to forward JSON status events into Mewty's Unix socket.
///
/// Always exits 0 on connection errors or when Mewty is not running so external CLI
/// workflows are never disrupted.

private struct CLIOptions {
    var event: String?
    var agent: String?
    var tabID: String?
    var socketPath: String?
    var cwd: String?
    var sessionID: String?
    var transcriptPath: String?
    var pid: Int?
    var positionalJSON: String?
    var showHelp = false
}

private func parseArguments(_ args: [String]) -> CLIOptions {
    var options = CLIOptions()
    var index = 1
    while index < args.count {
        let arg = args[index]
        switch arg {
        case "-h", "--help":
            options.showHelp = true
            index += 1
        case "--event", "-e":
            if index + 1 < args.count { options.event = args[index + 1]; index += 2 } else { index += 1 }
        case "--agent", "-a":
            if index + 1 < args.count { options.agent = args[index + 1]; index += 2 } else { index += 1 }
        case "--tab-id":
            if index + 1 < args.count { options.tabID = args[index + 1]; index += 2 } else { index += 1 }
        case "--socket":
            if index + 1 < args.count { options.socketPath = args[index + 1]; index += 2 } else { index += 1 }
        case "--cwd":
            if index + 1 < args.count { options.cwd = args[index + 1]; index += 2 } else { index += 1 }
        case "--session-id":
            if index + 1 < args.count { options.sessionID = args[index + 1]; index += 2 } else { index += 1 }
        case "--transcript-path":
            if index + 1 < args.count { options.transcriptPath = args[index + 1]; index += 2 } else { index += 1 }
        case "--pid":
            if index + 1 < args.count { options.pid = Int(args[index + 1]); index += 2 } else { index += 1 }
        default:
            // Support Codex `notify` style single positional JSON payload argument.
            if options.positionalJSON == nil, arg.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                options.positionalJSON = arg
            }
            index += 1
        }
    }
    return options
}

private func printUsage() {
    let usage = """
    Usage: mewty-hook [options] [json-payload]

    Reads an optional JSON hook payload from stdin (Mewty v1, Claude Code, Agy, or Codex)
    and forwards it to Mewty's local Unix socket ($MEWTY_SOCKET or /tmp/mewty-<uid>.sock).

    Options:
      -e, --event <name>          Event: running | waiting_input | idle | subagent_start | subagent_stop | session_end
      -a, --agent <name>          Agent: claude | codex | pi | agy
          --tab-id <uuid>         Override $MEWTY_TAB_ID
          --socket <path>         Override $MEWTY_SOCKET
          --cwd <path>            Working directory override
          --session-id <id>       Session identifier override
          --transcript-path <p>   Transcript JSONL path override
          --pid <pid>             Process ID override
      -h, --help                  Show this help message

    """
    if let data = usage.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func monotonicMillis() -> Int64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return Int64(ts.tv_sec) * 1000 + Int64(ts.tv_nsec) / 1_000_000
}

/// Reads up to `maxBytes` from stdin using `O_NONBLOCK` + per-iteration `poll` bounded by
/// an overall monotonic deadline so a parent keeping stdin open without EOF can never hang.
private func readBoundedStdin(
    maxBytes: Int = 256 * 1024,
    nonBlockingTimeoutMs: Int32? = nil,
    overallTimeoutMs: Int32 = 50
) -> Data {
    guard isatty(STDIN_FILENO) == 0 else { return Data() }

    let originalFlags = Darwin.fcntl(STDIN_FILENO, F_GETFL, 0)
    let addedNonBlock = originalFlags >= 0 && (originalFlags & O_NONBLOCK) == 0
    if addedNonBlock {
        _ = Darwin.fcntl(STDIN_FILENO, F_SETFL, originalFlags | O_NONBLOCK)
    }
    defer {
        if addedNonBlock {
            _ = Darwin.fcntl(STDIN_FILENO, F_SETFL, originalFlags)
        }
    }

    let startMs = monotonicMillis()
    let totalBudgetMs = Int64(max(overallTimeoutMs, nonBlockingTimeoutMs ?? 0))
    let deadlineMs = startMs + totalBudgetMs

    var data = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)

    while data.count < maxBytes {
        let remainingTotalMs = deadlineMs - monotonicMillis()
        if remainingTotalMs <= 0 {
            break
        }

        let waitMs: Int32
        if data.isEmpty, let initialTimeout = nonBlockingTimeoutMs {
            waitMs = Int32(min(Int64(max(0, initialTimeout)), remainingTotalMs))
        } else {
            waitMs = Int32(min(remainingTotalMs, Int64(Int32.max)))
        }

        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&pfd, 1, waitMs)
        if ready == 0 {
            break
        }
        if ready < 0 {
            if errno == EINTR {
                continue
            }
            break
        }

        if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
            break
        }

        var reachedEOF = false
        while data.count < maxBytes {
            let remaining = min(chunk.count, maxBytes - data.count)
            let count = Darwin.read(STDIN_FILENO, &chunk, remaining)
            if count > 0 {
                data.append(contentsOf: chunk[0 ..< count])
            } else if count == 0 {
                reachedEOF = true
                break
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                reachedEOF = true
                break
            }
        }

        if reachedEOF {
            break
        }
        if (pfd.revents & Int16(POLLHUP)) != 0 && (pfd.revents & Int16(POLLIN)) == 0 {
            break
        }
    }

    return data
}

private func resolveSocketPath(options: CLIOptions, environment: [String: String]) -> String? {
    if let explicit = options.socketPath, !explicit.isEmpty {
        return explicit
    }
    if let envPath = environment["MEWTY_SOCKET"], !envPath.isEmpty {
        return envPath
    }
    let fallback = "/tmp/mewty-\(getuid()).sock"
    if Darwin.access(fallback, F_OK) == 0 {
        return fallback
    }
    return nil
}

private func processBSDInfo(pid: pid_t) -> (ppid: pid_t, name: String)? {
    guard pid > 0 else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
    let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
    guard read == size else { return nil }

    let name: String = withUnsafePointer(to: &info.pbi_name) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { cStr in
            String(cString: cStr)
        }
    }
    return (ppid: pid_t(info.pbi_ppid), name: name)
}

private let wrapperShellNames: Set<String> = [
    "sh", "dash", "bash", "zsh", "fish", "ksh", "csh", "tcsh", "nu",
]

/// Captures the live process ancestry starting at `getppid()` while wrapper shells and
/// the invoking Coding Agent are still alive, returning the first non-shell caller PID
/// (skipping transient `/bin/sh -c` wrappers) plus the full ancestor chain for isolation checks.
private func resolveCallerAncestry() -> (callerPID: pid_t?, ancestors: [Int]) {
    let immediateParent = getppid()
    guard immediateParent > 1 else { return (nil, []) }

    var ancestors: [Int] = []
    var visited = Set<pid_t>()
    var nonShellCaller: pid_t?
    var cursor = immediateParent

    for _ in 0 ..< 16 {
        guard cursor > 1, visited.insert(cursor).inserted else { break }
        ancestors.append(Int(cursor))

        guard let info = processBSDInfo(pid: cursor) else { break }
        if nonShellCaller == nil {
            var cleaned = info.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if cleaned.hasPrefix("-") {
                cleaned.removeFirst()
            }
            if !cleaned.isEmpty, !wrapperShellNames.contains(cleaned) {
                nonShellCaller = cursor
            }
        }
        guard info.ppid > 1, info.ppid != cursor else { break }
        cursor = info.ppid
    }

    return (nonShellCaller ?? immediateParent, ancestors)
}

private func buildPayload(options: CLIOptions, stdinData: Data, environment: [String: String]) -> Data? {
    var payload: [String: Any] = [:]

    if let rawPositional = options.positionalJSON?.data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: rawPositional) as? [String: Any] {
        payload = parsed
    } else if !stdinData.isEmpty,
              let parsed = try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any] {
        payload = parsed
    }

    if let event = options.event, !event.isEmpty {
        payload["event"] = event
    }
    if let agent = options.agent, !agent.isEmpty {
        payload["agent"] = agent
    }
    if let explicitTabID = options.tabID, !explicitTabID.isEmpty {
        payload["tab_id"] = explicitTabID
    } else if payload["tab_id"] == nil, let envTabID = environment["MEWTY_TAB_ID"], !envTabID.isEmpty {
        payload["tab_id"] = envTabID
    }
    if let cwd = options.cwd, !cwd.isEmpty {
        payload["cwd"] = cwd
    } else if payload["cwd"] == nil {
        payload["cwd"] = FileManager.default.currentDirectoryPath
    }
    if let sessionID = options.sessionID, !sessionID.isEmpty {
        payload["session_id"] = sessionID
    }
    if let transcriptPath = options.transcriptPath, !transcriptPath.isEmpty {
        payload["transcript_path"] = transcriptPath
    }
    let ancestry = resolveCallerAncestry()
    if let pid = options.pid, pid > 0 {
        payload["pid"] = pid
    } else if payload["pid"] == nil, let callerPID = ancestry.callerPID, callerPID > 1 {
        payload["pid"] = Int(callerPID)
    }
    if payload["ancestor_pids"] == nil, !ancestry.ancestors.isEmpty {
        payload["ancestor_pids"] = ancestry.ancestors
    }
    if payload["v"] == nil {
        payload["v"] = 1
    }

    // Must contain a recognizable event discriminator to bother opening the socket.
    let hasDiscriminator = payload["event"] != nil
        || payload["hook_event_name"] != nil
        || payload["hookEventName"] != nil
        || payload["type"] != nil
    guard hasDiscriminator else {
        return nil
    }

    guard var serialized = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
        return nil
    }
    serialized.append(0x0A) // NDJSON newline terminator
    return serialized
}

private func makeUnixAddress(path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
    let pathUTF8 = Array(path.utf8)
    guard !pathUTF8.isEmpty, pathUTF8.count < maxPathLen else { return nil }

    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.initializeMemory(as: UInt8.self, repeating: 0)
        for (index, byte) in pathUTF8.enumerated() {
            raw[index] = byte
        }
    }
    return addr
}

private func sendToUnixSocket(path: String, data: Data) {
    guard var addr = makeUnixAddress(path: path) else { return }

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { Darwin.close(fd) }

    var noSigPipe: Int32 = 1
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var timeout = timeval(tv_sec: 0, tv_usec: 200_000) // 200ms safety cap
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return }

    data.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress else { return }
        var totalWritten = 0
        while totalWritten < data.count {
            let written = Darwin.write(fd, base.advanced(by: totalWritten), data.count - totalWritten)
            if written > 0 {
                totalWritten += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}

private func run() {
    let options = parseArguments(CommandLine.arguments)
    if options.showHelp {
        printUsage()
        return
    }

    let environment = ProcessInfo.processInfo.environment
    guard let socketPath = resolveSocketPath(options: options, environment: environment) else {
        return
    }

    let stdinData: Data
    if options.positionalJSON != nil {
        stdinData = Data()
    } else if options.event != nil {
        stdinData = readBoundedStdin(nonBlockingTimeoutMs: 5)
    } else {
        stdinData = readBoundedStdin()
    }
    guard let payload = buildPayload(options: options, stdinData: stdinData, environment: environment) else {
        return
    }

    sendToUnixSocket(path: socketPath, data: payload)
}

run()

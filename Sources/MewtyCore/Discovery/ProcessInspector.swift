import Darwin
import Foundation

/// Lightweight BSD process metadata obtained from a single `PROC_PIDTBSDINFO` kernel call.
public struct ProcessBasicInfo: Equatable, Sendable {
    public let ppid: pid_t
    public let pgid: pid_t
    public let name: String?
    public let startTime: Date?
    public let hasTerminal: Bool

    public init(ppid: pid_t, pgid: pid_t, name: String?, startTime: Date? = nil, hasTerminal: Bool = false) {
        self.ppid = ppid
        self.pgid = pgid
        self.name = name
        self.startTime = startTime
        self.hasTerminal = hasTerminal
    }
}

/// Aggregated result of a single event-driven foreground inspection for one tab PTY.
public struct ForegroundInspection: Equatable, Sendable {
    public let foregroundPID: pid_t
    public let workingDirectory: String?
    public let detectedAgent: AgentKind?
    public let agentPID: pid_t?
    public let agentStartTime: Date?
    /// Those of `AgentDescriptor.directoryVariables` that the agent's process has. `nil` if they
    /// cannot be read.
    public let agentEnvironment: [String: String]?
    public let isResumingSession: Bool
    /// Confirmed exact session ID from CLI flags, when present.
    public let resumedSessionID: String?
    public let resumedSessionPath: String?
    /// `true` when the CLI named a specific target (path, ID, or `--session`/`--session-id` flag).
    public let hasExplicitSessionTarget: Bool
    public let sshConnection: SSHConnectionInfo?
    public let sshPID: pid_t?
    public let foregroundProcess: ProcessDescriptor?

    public init(
        foregroundPID: pid_t,
        workingDirectory: String?,
        detectedAgent: AgentKind?,
        agentPID: pid_t?,
        agentStartTime: Date? = nil,
        agentEnvironment: [String: String]? = nil,
        isResumingSession: Bool = false,
        resumedSessionID: String? = nil,
        resumedSessionPath: String? = nil,
        hasExplicitSessionTarget: Bool? = nil,
        sshConnection: SSHConnectionInfo? = nil,
        sshPID: pid_t? = nil,
        foregroundProcess: ProcessDescriptor?
    ) {
        self.foregroundPID = foregroundPID
        self.workingDirectory = workingDirectory
        self.detectedAgent = detectedAgent
        self.agentPID = agentPID
        self.agentStartTime = agentStartTime
        self.agentEnvironment = agentEnvironment
        self.isResumingSession = isResumingSession
        self.resumedSessionID = resumedSessionID
        self.resumedSessionPath = resumedSessionPath
        self.hasExplicitSessionTarget = hasExplicitSessionTarget ?? (resumedSessionID != nil || resumedSessionPath != nil)
        self.sshConnection = sshConnection
        self.sshPID = sshPID
        self.foregroundProcess = foregroundProcess
    }
}

/// Zero-subprocess macOS process inspector built directly on Darwin `libproc`
/// (`proc_pidinfo`, `proc_pidpath`, `proc_listpids`) and
/// `sysctl(KERN_PROCARGS2)`. Runs in sub-millisecond time strictly on demand.
public enum ProcessInspector {
    /// Mirrors Darwin `<sys/proc_info.h>` `PROC_PIDPATHINFO_MAXSIZE` (`4 * MAXPATHLEN`),
    /// which is not imported as a Swift macro constant.
    private static let maxPathBufferSize = Int(MAXPATHLEN) * 4
    private static let maxProcArgsBytes = 1024 * 1024
    private static let maxTraversalDepth = 4
    private static let maxVisitedProcesses = 64
    private static let maxAncestorHops = 16

    /// Inspects the foreground process group (returned by `tcgetpgrp` / `terminalView.foregroundPid`),
    /// walking both its bounded descendant subtree and ancestors up to `hostPID` to locate any
    /// running Coding Agent and authoritative working directory.
    ///
    /// Uses lightweight `basicInfo` + `executablePath` first and fetches `KERN_PROCARGS2` /
    /// `PROC_PIDVNODEPATHINFO` lazily only when needed.
    public static func inspectForeground(
        pgidOrPID: pid_t,
        hostPID: pid_t = getpid()
    ) -> ForegroundInspection? {
        guard pgidOrPID > 1 else { return nil }

        // `tcgetpgrp` returns a process group ID. Usually `pgid == leader PID`, but in
        // pipelines where the leader exited, other members may still be alive in the pgrp.
        var seedPIDs = processGroupPIDs(pgid: pgidOrPID)
        if isProcessAlive(pid: pgidOrPID) {
            seedPIDs.removeAll { $0 == pgidOrPID }
            seedPIDs.insert(pgidOrPID, at: 0)
        } else if seedPIDs.isEmpty {
            return nil
        }

        // 1. BFS across the foreground process group and its bounded descendants.
        //    Real agent processes (direct binary or Node/Bun runtime running an agent script)
        //    take strict priority and stop BFS immediately; outer wrappers (`sh -c`, `env`, `npx`)
        //    are not agents, so BFS keeps descending into the real child process.
        //    Direct executable shell scripts (`/bin/sh /path/to/claude`) are kept as fallback so
        //    a real binary/runtime child spawned by the script still wins.
        var visited = Set<pid_t>()
        var queue: [(pid: pid_t, depth: Int)] = seedPIDs.map { ($0, 0) }
        var foregroundDescriptors: [ProcessDescriptor] = []
        var matchedAgent: (kind: AgentKind, process: ProcessDescriptor)?
        var fallbackScriptAgent: (kind: AgentKind, process: ProcessDescriptor)?
        var matchedSSH: (connection: SSHConnectionInfo, pid: pid_t)?

        var head = 0
        while head < queue.count && visited.count < maxVisitedProcesses {
            let (pid, depth) = queue[head]
            head += 1

            guard pid > 1, pid != hostPID, visited.insert(pid).inserted else { continue }
            guard let bsd = basicInfo(pid: pid) else { continue }
            let path = executablePath(pid: pid)
            let basic = ProcessDescriptor(
                pid: pid,
                ppid: bsd.ppid,
                executablePath: path,
                processName: bsd.name,
                arguments: [],
                workingDirectory: nil,
                startTime: bsd.startTime
            )

            let (descriptor, classification) = classifyWithLazyArgs(basic)
            foregroundDescriptors.append(descriptor)
            switch classification {
            case let .agent(kind):
                matchedAgent = (kind, descriptor)
            case let .scriptWrapper(kind):
                if fallbackScriptAgent == nil {
                    fallbackScriptAgent = (kind, descriptor)
                }
            case nil:
                break
            }
            if matchedAgent != nil {
                break
            }

            // Lazily inspect `argv` only for OpenSSH client processes (BFS order prefers the
            // outer target `ssh` over any child `ProxyJump`/`ProxyCommand` `ssh -W` helper).
            if matchedSSH == nil,
               SSHClassifier.isSSHProcess(
                   executablePath: descriptor.executablePath,
                   processName: descriptor.processName
               )
            {
                let sshArgs = descriptor.arguments.isEmpty
                    ? arguments(pid: pid)
                    : descriptor.arguments
                if let connection = SSHClassifier.parseConnection(arguments: sshArgs) {
                    matchedSSH = (connection, pid)
                }
            }

            if depth < maxTraversalDepth, matchedSSH?.pid != pid {
                let isForegroundShell = depth == 0 && AgentClassifier.isKnownShell(
                    basic.executablePath.map { ($0 as NSString).lastPathComponent } ?? basic.processName ?? ""
                )
                for child in childPIDs(of: pid) where !visited.contains(child) {
                    if isForegroundShell {
                        // A foreground shell's background jobs (`set -m; cmd &`) live in their own
                        // process group; only descend into children sharing the shell's pgid.
                        guard basicInfo(pid: child)?.pgid == bsd.pgid else { continue }
                    }
                    queue.append((child, depth + 1))
                }
            }
        }

        if matchedAgent == nil {
            matchedAgent = fallbackScriptAgent
        }

        guard let rawPrimary = foregroundDescriptors.first else {
            return nil
        }

        // 2. If no agent was found in foreground/descendants, walk ancestors up to Mewty
        //    in case an Agent temporarily yielded the controlling TTY to a child tool.
        //    Never promote an outer wrapper (`sh -c`, `env`, `npx`) as a matched ancestor agent.
        if matchedAgent == nil {
            var ancestorPID = rawPrimary.ppid
            for _ in 0 ..< maxAncestorHops {
                guard ancestorPID > 1, ancestorPID != hostPID, !visited.contains(ancestorPID) else {
                    break
                }
                visited.insert(ancestorPID)
                guard let ancestorBasic = inspectBasic(pid: ancestorPID) else { break }

                let (ancestorDesc, classification) = classifyWithLazyArgs(ancestorBasic)
                switch classification {
                case let .agent(kind):
                    matchedAgent = (kind, ancestorDesc)
                case let .scriptWrapper(kind):
                    if fallbackScriptAgent == nil {
                        fallbackScriptAgent = (kind, ancestorDesc)
                    }
                case nil:
                    break
                }
                if matchedAgent != nil {
                    break
                }
                ancestorPID = ancestorBasic.ppid
            }
            if matchedAgent == nil {
                matchedAgent = fallbackScriptAgent
            }
        }

        // Lazily resolve authoritative CWD only for the matched agent / primary process.
        let primaryCwd = workingDirectory(pid: rawPrimary.pid)
        let agentCwd: String?
        let resumeInfo: AgentClassifier.ResumeInvocationInfo?
        var primaryArgs = rawPrimary.arguments
        if let matched = matchedAgent {
            let agentPID = matched.process.pid
            agentCwd = (agentPID == rawPrimary.pid) ? primaryCwd : workingDirectory(pid: agentPID)
            let agentArgs = matched.process.arguments.isEmpty
                ? arguments(pid: agentPID)
                : matched.process.arguments
            if agentPID == rawPrimary.pid && primaryArgs.isEmpty {
                primaryArgs = agentArgs
            }
            resumeInfo = AgentClassifier.parseResumeInfo(arguments: agentArgs)
        } else {
            agentCwd = nil
            resumeInfo = nil
        }

        var preferredCwd = agentCwd ?? primaryCwd
        if preferredCwd == nil {
            // Avoid `.lazy.compactMap` over an impure Darwin syscall: Swift's
            // `LazyFilterSequence` evaluates the transform twice (for filtering
            // and subscripting) and force-unwraps on the second call, crashing
            // if the process exits between the two `proc_pidinfo` calls.
            for descriptor in foregroundDescriptors.dropFirst() {
                if let cwd = workingDirectory(pid: descriptor.pid) {
                    preferredCwd = cwd
                    break
                }
            }
        }

        let primaryProcess = ProcessDescriptor(
            pid: rawPrimary.pid,
            ppid: rawPrimary.ppid,
            executablePath: rawPrimary.executablePath,
            processName: rawPrimary.processName,
            arguments: primaryArgs,
            workingDirectory: primaryCwd,
            startTime: rawPrimary.startTime
        )

        return ForegroundInspection(
            foregroundPID: primaryProcess.pid,
            workingDirectory: preferredCwd,
            detectedAgent: matchedAgent?.kind,
            agentPID: matchedAgent?.process.pid,
            agentStartTime: matchedAgent?.process.startTime,
            agentEnvironment: matchedAgent.flatMap {
                environment(pid: $0.process.pid, names: AgentDescriptor.directoryVariables)
            },
            isResumingSession: resumeInfo?.isResuming ?? false,
            resumedSessionID: resumeInfo?.sessionID,
            resumedSessionPath: matchedAgent?.kind == .pi ? resumeInfo?.sessionPath : nil,
            hasExplicitSessionTarget: resumeInfo?.hasExplicitSessionTarget ?? false,
            sshConnection: matchedAgent == nil ? matchedSSH?.connection : nil,
            sshPID: matchedAgent == nil ? matchedSSH?.pid : nil,
            foregroundProcess: primaryProcess
        )
    }

    /// Collects a deduplicated bounded process tree snapshot for the foreground & tracked agent PIDs.
    public static func collectProcessTree(
        foregroundPID: pid_t?,
        trackedAgentPID: pid_t?,
        maxChildrenPerNode: Int = 8
    ) -> [ProcessDescriptor] {
        guard let fg = foregroundPID ?? trackedAgentPID else { return [] }

        var result: [ProcessDescriptor] = []
        var visited = Set<pid_t>()

        func appendIfPresent(_ pid: pid_t) {
            guard pid > 1, visited.insert(pid).inserted else { return }
            if let desc = inspect(pid: pid) {
                result.append(desc)
            }
        }

        if let tracked = trackedAgentPID {
            appendIfPresent(tracked)
            for child in childPIDs(of: tracked).prefix(maxChildrenPerNode) {
                appendIfPresent(child)
            }
        }
        appendIfPresent(fg)
        for child in childPIDs(of: fg).prefix(maxChildrenPerNode) {
            appendIfPresent(child)
        }
        return result
    }

    /// Lightweight inspection reading only BSD name/ppid/startTime and executable path
    /// (no `KERN_PROCARGS2` or `PROC_PIDVNODEPATHINFO` syscalls).
    public static func inspectBasic(pid: pid_t) -> ProcessDescriptor? {
        guard pid > 0 else { return nil }
        let bsd = basicInfo(pid: pid)
        let path = executablePath(pid: pid)
        guard bsd != nil || path != nil else { return nil }

        return ProcessDescriptor(
            pid: pid,
            ppid: bsd?.ppid ?? 0,
            executablePath: path,
            processName: bsd?.name,
            arguments: [],
            workingDirectory: nil,
            startTime: bsd?.startTime
        )
    }

    /// Reads executable path, BSD name/ppid/startTime, command-line arguments, and CWD for a single PID.
    public static func inspect(pid: pid_t) -> ProcessDescriptor? {
        guard pid > 0 else { return nil }
        let bsd = basicInfo(pid: pid)
        let path = executablePath(pid: pid)
        let args = arguments(pid: pid)
        let cwd = workingDirectory(pid: pid)

        guard bsd != nil || path != nil || !args.isEmpty else {
            return nil
        }

        return ProcessDescriptor(
            pid: pid,
            ppid: bsd?.ppid ?? 0,
            executablePath: path,
            processName: bsd?.name,
            arguments: args,
            workingDirectory: cwd,
            startTime: bsd?.startTime
        )
    }

    /// Authoritative current working directory of `pid` via `PROC_PIDVNODEPATHINFO`.
    public static func workingDirectory(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard result == size else { return nil }

        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            StringSanitizers.decodeFixedCString(from: raw)
        }
    }

    /// The files and directories `pid` has open, in the order of their descriptors.
    static func openPaths(pid: pid_t) -> [String] {
        guard pid > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        let estimatedBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimatedBytes > 0 else { return [] }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimatedBytes) / stride + 16)
        let bytes = descriptors.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        guard bytes > 0 else { return [] }

        return descriptors.prefix(Int(bytes) / stride).compactMap { descriptor in
            guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
                return nil
            }
            return withUnsafeBytes(of: &info.pvip.vip_path) { StringSanitizers.decodeFixedCString(from: $0) }
        }
    }

    /// The processes that run the same program as `pid` in a terminal, without `pid` itself.
    static func otherInstances(of pid: pid_t) -> [pid_t] {
        guard let name = basicInfo(pid: pid)?.name else { return [] }
        return collectPIDs(
            estimate: { proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0) },
            fetch: { buffer, size in proc_listpids(UInt32(PROC_ALL_PIDS), 0, buffer, size) }
        ).filter { other in
            guard other != pid, let info = basicInfo(pid: other) else { return false }
            return info.name == name && info.hasTerminal
        }
    }

    /// Full resolved executable path of `pid` via `proc_pidpath`.
    public static func executablePath(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: maxPathBufferSize)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            let count = min(Int(length), raw.count)
            return StringSanitizers.decodeFixedCString(
                from: UnsafeRawBufferPointer(rebasing: raw[0 ..< count])
            )
        }
    }

    /// Reads parent PID, process group ID, BSD process name, and kernel start timestamp
    /// via `PROC_PIDTBSDINFO`.
    public static func basicInfo(pid: pid_t) -> ProcessBasicInfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else { return nil }

        let longName = withUnsafeBytes(of: &info.pbi_name) { raw in
            StringSanitizers.decodeFixedCString(from: raw)
        }
        let commName = withUnsafeBytes(of: &info.pbi_comm) { raw in
            StringSanitizers.decodeFixedCString(from: raw)
        }
        let startTime: Date?
        if info.pbi_start_tvsec > 0 {
            let seconds = TimeInterval(info.pbi_start_tvsec)
                + TimeInterval(info.pbi_start_tvusec) / 1_000_000.0
            startTime = Date(timeIntervalSince1970: seconds)
        } else {
            startTime = nil
        }
        return ProcessBasicInfo(
            ppid: pid_t(info.pbi_ppid),
            pgid: pid_t(info.pbi_pgid),
            name: longName ?? commName,
            startTime: startTime,
            hasTerminal: info.e_tdev != 0 && info.e_tdev != UInt32.max
        )
    }

    /// Returns direct child PIDs of `pid` via `proc_listpids(PROC_PPID_ONLY, ...)`. Unlike it,
    /// `proc_listchildpids` returns a number of processes rather than of bytes.
    public static func childPIDs(of pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        return collectPIDs(
            estimate: { proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), nil, 0) },
            fetch: { buffer, size in proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), buffer, size) }
        )
    }

    /// Returns all PIDs belonging to process group `pgid` via `proc_listpids(PROC_PGRP_ONLY, ...)`.
    public static func processGroupPIDs(pgid: pid_t) -> [pid_t] {
        guard pgid > 0 else { return [] }
        return collectPIDs(
            estimate: { proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), nil, 0) },
            fetch: { buffer, size in proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), buffer, size) }
        )
    }

    /// Checked only at close time. A pipeline can outlive its group leader, and a foreground
    /// shell running `-c` or a script file counts as a job while an idle interactive shell does not.
    static func hasForegroundJob(_ pgid: pid_t) -> Bool {
        guard pgid > 1 else { return false }
        func isJob(_ pid: pid_t) -> Bool {
            guard let name = basicInfo(pid: pid)?.name, name != "login",
                  isProcessAlive(pid: pid)
            else { return false }
            if AgentClassifier.isKnownShell(name) {
                return AgentClassifier.isShellRunningCommand(arguments: arguments(pid: pid))
            }
            return true
        }
        return isJob(pgid) || processGroupPIDs(pgid: pgid).contains { $0 != pgid && isJob($0) }
    }

    /// Checks whether `pid` is currently alive and non-zombie in the kernel process table.
    public static func isProcessAlive(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let rc = kill(pid, 0)
        guard rc == 0 || errno == EPERM else { return false }

        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            return info.pbi_status != UInt32(SZOMB)
        }
        return true
    }

    private static func classifyWithLazyArgs(
        _ basic: ProcessDescriptor
    ) -> (descriptor: ProcessDescriptor, classification: AgentClassifier.ProcessClassification?) {
        if let direct = AgentClassifier.classifyProcess(basic) {
            return (basic, direct)
        }
        guard !AgentClassifier.isIgnoredHelper(
            executablePath: basic.executablePath,
            processName: basic.processName
        ), AgentClassifier.needsArgumentsForClassification(
            executablePath: basic.executablePath,
            processName: basic.processName
        ) else {
            return (basic, nil)
        }
        let args = arguments(pid: basic.pid)
        guard !args.isEmpty else {
            return (basic, nil)
        }
        let enriched = ProcessDescriptor(
            pid: basic.pid,
            ppid: basic.ppid,
            executablePath: basic.executablePath,
            processName: basic.processName,
            arguments: args,
            workingDirectory: nil,
            startTime: basic.startTime
        )
        return (enriched, AgentClassifier.classifyProcess(enriched))
    }

    /// Reads the `argv` of `pid`.
    public static func arguments(pid: pid_t) -> [String] {
        procArgs2(pid: pid).map(parseProcArgs2) ?? []
    }

    /// Reads the variables called `names` from the environment `pid` was started with. Returns `nil`
    /// if the kernel does not show it, as for programs that are part of macOS.
    static func environment(pid: pid_t, names: Set<String>) -> [String: String]? {
        guard let entries = procArgs2(pid: pid).map(environmentEntries), !entries.isEmpty else { return nil }
        var environment: [String: String] = [:]
        for entry in entries {
            guard let separator = entry.firstIndex(of: "=") else { continue }
            let name = String(entry[..<separator])
            if names.contains(name) {
                environment[name] = String(entry[entry.index(after: separator)...])
            }
        }
        return environment
    }

    /// Fetches `sysctl([CTL_KERN, KERN_PROCARGS2, pid])`.
    /// Allocates the kernel-reported buffer size (capped at 1MB) and retries once on `ENOMEM`
    /// if the target process's environment grew between size query and fetch.
    private static func procArgs2(pid: pid_t) -> Data? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size
        else {
            return nil
        }

        var allocSize = min(size + 1024, maxProcArgsBytes)
        for attempt in 0 ..< 2 {
            var buffer = Data(count: allocSize)
            var actualSize = allocSize
            let (status, err): (Int32, Int32) = buffer.withUnsafeMutableBytes { raw in
                let rc = sysctl(&mib, UInt32(mib.count), raw.baseAddress, &actualSize, nil, 0)
                return (rc, rc == 0 ? 0 : errno)
            }
            if status == 0 {
                guard actualSize > MemoryLayout<Int32>.size else { return nil }
                return buffer.prefix(actualSize)
            }
            if err == ENOMEM && attempt == 0 && allocSize < maxProcArgsBytes {
                allocSize = min(allocSize * 2, maxProcArgsBytes)
                continue
            }
            return nil
        }
        return nil
    }

    /// Parses the `argv` strings (`0 ..< argc`) out of a Darwin `KERN_PROCARGS2` buffer.
    public static func parseProcArgs2(_ data: Data) -> [String] {
        strings(inProcArgs2: data).arguments
    }

    static func environmentEntries(_ data: Data) -> [String] {
        strings(inProcArgs2: data).environment
    }

    /// Layout returned by the XNU kernel:
    /// `[argc: Int32][exec_path\0][\0 padding...][argv[0]\0][argv[1]\0]...[envp[0]\0]...[\0][apple...]`
    private static func strings(inProcArgs2 data: Data) -> (arguments: [String], environment: [String]) {
        data.withUnsafeBytes { raw in
            guard raw.count > MemoryLayout<Int32>.size else { return ([], []) }
            let argc = min(Int(raw.loadUnaligned(as: Int32.self)), 1024)
            guard argc > 0 else { return ([], []) }

            var cursor = MemoryLayout<Int32>.size
            func nextString() -> String {
                let start = cursor
                while cursor < raw.count, raw[cursor] != 0 { cursor += 1 }
                defer { cursor += 1 }
                return String(decoding: UnsafeRawBufferPointer(rebasing: raw[start ..< cursor]), as: UTF8.self)
            }

            // `exec_path` and the padding that aligns `argv[0]`.
            _ = nextString()
            while cursor < raw.count, raw[cursor] == 0 { cursor += 1 }

            var arguments: [String] = []
            while arguments.count < argc, cursor < raw.count {
                arguments.append(nextString())
            }
            var environment: [String] = []
            while cursor < raw.count, raw[cursor] != 0 {
                environment.append(nextString())
            }
            return (arguments, environment)
        }
    }

    // MARK: - Shared libproc PID Collector

    private static func collectPIDs(
        estimate: () -> Int32,
        fetch: (UnsafeMutableRawPointer?, Int32) -> Int32
    ) -> [pid_t] {
        let estimatedBytes = estimate()
        guard estimatedBytes > 0 else { return [] }

        // Allocate headroom in case new processes spawned between size query and fetch.
        let capacity = Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 16
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBytes { raw -> Int32 in
            fetch(raw.baseAddress, Int32(raw.count))
        }
        guard actualBytes > 0 else { return [] }
        let count = min(capacity, Int(actualBytes) / MemoryLayout<pid_t>.stride)
        return pids.prefix(count).filter { $0 > 0 }
    }
}

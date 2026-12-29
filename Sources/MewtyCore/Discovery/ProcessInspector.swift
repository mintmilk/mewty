import Darwin
import Foundation

/// Lightweight BSD process metadata obtained from a single `PROC_PIDTBSDINFO` kernel call.
public struct ProcessBasicInfo: Equatable, Sendable {
    public let ppid: pid_t
    public let pgid: pid_t
    public let name: String?
    public let startTime: Date?

    public init(ppid: pid_t, pgid: pid_t, name: String?, startTime: Date? = nil) {
        self.ppid = ppid
        self.pgid = pgid
        self.name = name
        self.startTime = startTime
    }
}

/// Aggregated result of a single event-driven foreground inspection for one tab PTY.
public struct ForegroundInspection: Equatable, Sendable {
    public let foregroundPID: pid_t
    public let workingDirectory: String?
    public let detectedAgent: AgentKind?
    public let agentPID: pid_t?
    public let agentStartTime: Date?
    public let isResumingSession: Bool
    public let resumedSessionID: String?
    public let foregroundProcess: ProcessDescriptor?

    public init(
        foregroundPID: pid_t,
        workingDirectory: String?,
        detectedAgent: AgentKind?,
        agentPID: pid_t?,
        agentStartTime: Date? = nil,
        isResumingSession: Bool = false,
        resumedSessionID: String? = nil,
        foregroundProcess: ProcessDescriptor?
    ) {
        self.foregroundPID = foregroundPID
        self.workingDirectory = workingDirectory
        self.detectedAgent = detectedAgent
        self.agentPID = agentPID
        self.agentStartTime = agentStartTime
        self.isResumingSession = isResumingSession
        self.resumedSessionID = resumedSessionID
        self.foregroundProcess = foregroundProcess
    }
}

/// Zero-subprocess macOS process inspector built directly on Darwin `libproc`
/// (`proc_pidinfo`, `proc_pidpath`, `proc_listchildpids`, `proc_listpgrp`) and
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
        var visited = Set<pid_t>()
        var queue: [(pid: pid_t, depth: Int)] = seedPIDs.map { ($0, 0) }
        var foregroundDescriptors: [ProcessDescriptor] = []
        var matchedAgent: (kind: AgentKind, process: ProcessDescriptor)?

        var head = 0
        while head < queue.count && visited.count < maxVisitedProcesses {
            let (pid, depth) = queue[head]
            head += 1

            guard pid > 1, pid != hostPID, visited.insert(pid).inserted else { continue }
            guard let basic = inspectBasic(pid: pid) else { continue }

            var descriptor = basic
            if matchedAgent == nil {
                if let directKind = AgentClassifier.classify(process: basic) {
                    matchedAgent = (directKind, basic)
                } else if !AgentClassifier.isIgnoredHelper(
                    executablePath: basic.executablePath,
                    processName: basic.processName
                ) {
                    let args = arguments(pid: pid)
                    if !args.isEmpty {
                        descriptor = ProcessDescriptor(
                            pid: basic.pid,
                            ppid: basic.ppid,
                            executablePath: basic.executablePath,
                            processName: basic.processName,
                            arguments: args,
                            workingDirectory: nil,
                            startTime: basic.startTime
                        )
                        if let kind = AgentClassifier.classify(process: descriptor) {
                            matchedAgent = (kind, descriptor)
                        }
                    }
                }
            }

            foregroundDescriptors.append(descriptor)

            if depth < maxTraversalDepth {
                for child in childPIDs(of: pid) where !visited.contains(child) {
                    queue.append((child, depth + 1))
                }
            }
        }

        guard let rawPrimary = foregroundDescriptors.first else {
            return nil
        }

        // 2. If no agent was found in foreground/descendants, walk ancestors up to Mewty
        //    in case an Agent temporarily yielded the controlling TTY to a child tool.
        if matchedAgent == nil {
            var ancestorPID = rawPrimary.ppid
            for _ in 0 ..< maxAncestorHops {
                guard ancestorPID > 1, ancestorPID != hostPID, !visited.contains(ancestorPID) else {
                    break
                }
                visited.insert(ancestorPID)
                guard let ancestorBasic = inspectBasic(pid: ancestorPID) else { break }

                if let directKind = AgentClassifier.classify(process: ancestorBasic) {
                    matchedAgent = (directKind, ancestorBasic)
                    break
                }
                if !AgentClassifier.isIgnoredHelper(
                    executablePath: ancestorBasic.executablePath,
                    processName: ancestorBasic.processName
                ) {
                    let args = arguments(pid: ancestorPID)
                    if !args.isEmpty {
                        let fullAncestor = ProcessDescriptor(
                            pid: ancestorBasic.pid,
                            ppid: ancestorBasic.ppid,
                            executablePath: ancestorBasic.executablePath,
                            processName: ancestorBasic.processName,
                            arguments: args,
                            workingDirectory: nil,
                            startTime: ancestorBasic.startTime
                        )
                        if let kind = AgentClassifier.classify(process: fullAncestor) {
                            matchedAgent = (kind, fullAncestor)
                            break
                        }
                    }
                }
                ancestorPID = ancestorBasic.ppid
            }
        }

        // Lazily resolve authoritative CWD only for the matched agent / primary process.
        let primaryCwd = workingDirectory(pid: rawPrimary.pid)
        let agentCwd: String?
        let isResumingSession: Bool
        let resumedSessionID: String?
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
            isResumingSession = AgentClassifier.isResumingSession(
                arguments: agentArgs,
                agentKind: matched.kind
            )
            resumedSessionID = AgentClassifier.resumedSessionID(
                arguments: agentArgs,
                agentKind: matched.kind
            )
        } else {
            agentCwd = nil
            isResumingSession = false
            resumedSessionID = nil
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
            isResumingSession: isResumingSession,
            resumedSessionID: resumedSessionID,
            foregroundProcess: primaryProcess
        )
    }

    /// Collects a deduplicated bounded process tree snapshot for the foreground & tracked agent PIDs.
    /// Shared by `TerminalSession.currentProcessTree()` and `MainWindowController` async refresh.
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
            startTime: startTime
        )
    }

    /// Returns direct child PIDs of `pid` via `proc_listchildpids`.
    public static func childPIDs(of pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        return collectPIDs(
            estimate: { proc_listchildpids(pid, nil, 0) },
            fetch: { buffer, size in proc_listchildpids(pid, buffer, size) }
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

    /// Checks whether `pid` is currently alive in the kernel process table.
    public static func isProcessAlive(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    /// Walks up `pid`'s parent chain (up to `maxHops` hops) and returns all ancestor PIDs (`> 1`).
    /// Enables O(1) ancestry lookups across many tabs with a single kernel walk.
    public static func ancestorPIDs(of pid: pid_t, maxHops: Int = 16) -> Set<pid_t> {
        guard pid > 1, maxHops > 0 else { return [] }
        var ancestors = Set<pid_t>()
        var current = pid

        for _ in 0 ..< maxHops {
            guard let info = basicInfo(pid: current) else { break }
            let parent = info.ppid
            guard parent > 1, parent != current, ancestors.insert(parent).inserted else {
                break
            }
            current = parent
        }
        return ancestors
    }

    /// Returns `true` if `candidatePID` is equal to `ancestorPID` or descends from it.
    public static func isDescendant(pid candidatePID: pid_t, of ancestorPID: pid_t) -> Bool {
        guard candidatePID > 0, ancestorPID > 0 else { return false }
        if candidatePID == ancestorPID { return true }
        var current = candidatePID
        for _ in 0 ..< maxAncestorHops {
            guard let info = basicInfo(pid: current) else { return false }
            if info.ppid == ancestorPID {
                return true
            }
            if info.ppid <= 1 || info.ppid == current {
                return false
            }
            current = info.ppid
        }
        return false
    }

    /// Reads `argv` for `pid` using `sysctl([CTL_KERN, KERN_PROCARGS2, pid])`.
    /// Allocates the kernel-reported buffer size (capped at 1MB) and retries once on `ENOMEM`
    /// if the target process's environment grew between size query and fetch.
    public static func arguments(pid: pid_t) -> [String] {
        guard pid > 0 else { return [] }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size
        else {
            return []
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
                guard actualSize > MemoryLayout<Int32>.size else { return [] }
                return parseProcArgs2(buffer.prefix(actualSize))
            }
            if err == ENOMEM && attempt == 0 && allocSize < maxProcArgsBytes {
                allocSize = min(allocSize * 2, maxProcArgsBytes)
                continue
            }
            return []
        }
        return []
    }

    /// Parses Darwin `KERN_PROCARGS2` raw buffer directly into `argv` strings (`0 ..< argc`)
    /// with zero intermediate byte-array copy.
    ///
    /// Layout returned by the XNU kernel:
    /// `[argc: Int32][exec_path\0][\0 padding...][argv[0]\0][argv[1]\0]...[envp...]`
    public static func parseProcArgs2(_ data: Data) -> [String] {
        let int32Size = MemoryLayout<Int32>.size
        guard data.count > int32Size else { return [] }

        return data.withUnsafeBytes { raw -> [String] in
            let argc = raw.loadUnaligned(as: Int32.self)
            guard argc > 0 else { return [] }
            let safeArgc = min(Int(argc), 1024)

            let totalBytes = raw.count
            var cursor = int32Size

            // 1. Skip `exec_path` up to its terminating NUL.
            while cursor < totalBytes && raw[cursor] != 0 {
                cursor += 1
            }
            // 2. Skip NUL alignment padding between `exec_path` and `argv[0]`.
            while cursor < totalBytes && raw[cursor] == 0 {
                cursor += 1
            }

            // 3. Extract exactly `argc` NUL-terminated argument strings directly from `raw`.
            var args: [String] = []
            args.reserveCapacity(min(safeArgc, 16))
            while args.count < safeArgc && cursor < totalBytes {
                let start = cursor
                while cursor < totalBytes && raw[cursor] != 0 {
                    cursor += 1
                }
                let slice = UnsafeRawBufferPointer(rebasing: raw[start ..< cursor])
                args.append(String(decoding: slice, as: UTF8.self))
                if cursor < totalBytes && raw[cursor] == 0 {
                    cursor += 1
                }
            }
            return args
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

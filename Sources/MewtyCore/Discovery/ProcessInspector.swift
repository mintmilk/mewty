import Darwin
import Foundation

/// Aggregated result of a single event-driven foreground inspection for one tab PTY.
public struct ForegroundInspection: Equatable, Sendable {
    public let foregroundPID: pid_t
    public let workingDirectory: String?
    public let detectedAgent: AgentKind?
    public let agentPID: pid_t?
    public let foregroundProcess: ProcessDescriptor?

    public init(
        foregroundPID: pid_t,
        workingDirectory: String?,
        detectedAgent: AgentKind?,
        agentPID: pid_t?,
        foregroundProcess: ProcessDescriptor?
    ) {
        self.foregroundPID = foregroundPID
        self.workingDirectory = workingDirectory
        self.detectedAgent = detectedAgent
        self.agentPID = agentPID
        self.foregroundProcess = foregroundProcess
    }
}

/// Zero-subprocess macOS process inspector built directly on Darwin `libproc`
/// (`proc_pidinfo`, `proc_pidpath`, `proc_listchildpids`, `proc_listpgrp`) and
/// `sysctl(KERN_PROCARGS2)`. Runs in sub-millisecond time strictly on demand.
public enum ProcessInspector {
    private static let maxPathBufferSize = Int(MAXPATHLEN) * 4
    private static let maxTraversalDepth = 4
    private static let maxVisitedProcesses = 64
    private static let maxAncestorHops = 8

    /// Inspects the foreground process group (returned by `tcgetpgrp` / `terminalView.foregroundPid`),
    /// walking both its bounded descendant subtree and ancestors up to `hostPID` to locate any
    /// running Coding Agent and authoritative working directory.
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

        var head = 0
        while head < queue.count && visited.count < maxVisitedProcesses {
            let (pid, depth) = queue[head]
            head += 1

            guard pid > 1, pid != hostPID, visited.insert(pid).inserted else { continue }
            guard let descriptor = inspect(pid: pid) else { continue }
            foregroundDescriptors.append(descriptor)

            if depth < maxTraversalDepth {
                for child in childPIDs(of: pid) where !visited.contains(child) {
                    queue.append((child, depth + 1))
                }
            }
        }

        guard let primaryProcess = foregroundDescriptors.first else {
            return nil
        }

        var matchedAgent = AgentClassifier.classifyFirstMatch(in: foregroundDescriptors)

        // 2. If no agent was found in foreground/descendants, walk ancestors up to Mewty
        //    in case an Agent temporarily yielded the controlling TTY to a child tool.
        if matchedAgent == nil {
            var ancestorPID = primaryProcess.ppid
            for _ in 0 ..< maxAncestorHops {
                guard ancestorPID > 1, ancestorPID != hostPID, !visited.contains(ancestorPID) else {
                    break
                }
                visited.insert(ancestorPID)
                guard let ancestor = inspect(pid: ancestorPID) else { break }
                if let kind = AgentClassifier.classify(process: ancestor) {
                    matchedAgent = (kind, ancestor)
                    break
                }
                ancestorPID = ancestor.ppid
            }
        }

        let preferredCwd = matchedAgent?.process.workingDirectory
            ?? primaryProcess.workingDirectory
            ?? foregroundDescriptors.compactMap(\.workingDirectory).first

        return ForegroundInspection(
            foregroundPID: primaryProcess.pid,
            workingDirectory: preferredCwd,
            detectedAgent: matchedAgent?.kind,
            agentPID: matchedAgent?.process.pid,
            foregroundProcess: primaryProcess
        )
    }

    /// Reads executable path, BSD name/ppid, command-line arguments, and CWD for a single PID.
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
            workingDirectory: cwd
        )
    }

    /// Authoritative current working directory of `pid` via `PROC_PIDVNODEPATHINFO`.
    public static func workingDirectory(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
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

    /// Full resolved executable path of `pid` via `proc_pidpath`.
    public static func executablePath(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: maxPathBufferSize)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        return path.isEmpty ? nil : path
    }

    /// Reads parent PID and BSD process name via `PROC_PIDTBSDINFO`.
    public static func basicInfo(pid: pid_t) -> (ppid: pid_t, pgid: pid_t, name: String?)? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else { return nil }

        let longName = withUnsafeBytes(of: info.pbi_name) { raw -> String? in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return nil }
            let value = String(cString: base)
            return value.isEmpty ? nil : value
        }
        let commName = withUnsafeBytes(of: info.pbi_comm) { raw -> String? in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return nil }
            let value = String(cString: base)
            return value.isEmpty ? nil : value
        }
        return (pid_t(info.pbi_ppid), pid_t(info.pbi_pgid), longName ?? commName)
    }

    /// Returns direct child PIDs of `pid` via `proc_listchildpids`.
    public static func childPIDs(of pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        let estimatedBytes = proc_listchildpids(pid, nil, 0)
        guard estimatedBytes > 0 else { return [] }

        // Allocate headroom in case new children spawned between size query and fetch.
        let capacity = Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 16
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBytes { raw -> Int32 in
            proc_listchildpids(pid, raw.baseAddress, Int32(raw.count))
        }
        guard actualBytes > 0 else { return [] }
        let count = min(capacity, Int(actualBytes) / MemoryLayout<pid_t>.stride)
        return pids.prefix(count).filter { $0 > 0 }
    }

    /// Returns all PIDs belonging to process group `pgid` via `proc_listpids(PROC_PGRP_ONLY, ...)`.
    public static func processGroupPIDs(pgid: pid_t) -> [pid_t] {
        guard pgid > 0 else { return [] }
        let estimatedBytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), nil, 0)
        guard estimatedBytes > 0 else { return [] }

        let capacity = Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 16
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBytes { raw -> Int32 in
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), raw.baseAddress, Int32(raw.count))
        }
        guard actualBytes > 0 else { return [] }
        let count = min(capacity, Int(actualBytes) / MemoryLayout<pid_t>.stride)
        return pids.prefix(count).filter { $0 > 0 }
    }

    /// Checks whether `pid` is currently alive in the kernel process table.
    public static func isProcessAlive(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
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
    public static func arguments(pid: pid_t) -> [String] {
        guard pid > 0 else { return [] }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return []
        }

        // Cap buffer to avoid excessive allocation on huge environments while still reading argv.
        let cappedSize = min(size + 1024, 256 * 1024)
        var buffer = Data(count: cappedSize)
        var actualSize = cappedSize
        let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            sysctl(&mib, UInt32(mib.count), raw.baseAddress, &actualSize, nil, 0)
        }
        guard status == 0, actualSize > MemoryLayout<Int32>.size else {
            return []
        }

        return parseProcArgs2(buffer.prefix(actualSize))
    }

    /// Parses Darwin `KERN_PROCARGS2` raw buffer into `argv` strings (`0 ..< argc`).
    ///
    /// Layout returned by the XNU kernel:
    /// `[argc: Int32][exec_path\0][\0 padding...][argv[0]\0][argv[1]\0]...[envp...]`
    public static func parseProcArgs2(_ data: Data) -> [String] {
        let int32Size = MemoryLayout<Int32>.size
        guard data.count > int32Size else { return [] }

        let argc = data.withUnsafeBytes { raw -> Int32 in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0 else { return [] }
        let safeArgc = min(Int(argc), 1024)

        let bytes = Array(data)
        var cursor = int32Size

        // 1. Skip `exec_path` up to its terminating NUL.
        while cursor < bytes.count && bytes[cursor] != 0 {
            cursor += 1
        }
        // 2. Skip NUL alignment padding between `exec_path` and `argv[0]`.
        while cursor < bytes.count && bytes[cursor] == 0 {
            cursor += 1
        }

        // 3. Extract exactly `argc` NUL-terminated argument strings.
        var args: [String] = []
        args.reserveCapacity(min(safeArgc, 16))
        while args.count < safeArgc && cursor < bytes.count {
            let start = cursor
            while cursor < bytes.count && bytes[cursor] != 0 {
                cursor += 1
            }
            let slice = bytes[start ..< cursor]
            let decoded = String(decoding: slice, as: UTF8.self)
            args.append(decoded)
            if cursor < bytes.count && bytes[cursor] == 0 {
                cursor += 1
            }
        }
        return args
    }
}

import Darwin
import Dispatch
import Foundation
import OSLog

public enum HookSocketError: Error, LocalizedError, Sendable {
    case pathTooLong(String)
    case unsafeSocketPath(String)
    case socketAlreadyInUse(String)
    case socketCreationFailed(Int32)
    case bindFailed(String, Int32)
    case listenFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case let .pathTooLong(path):
            "Unix socket path exceeds macOS sun_path limit: \(path)"
        case let .unsafeSocketPath(path):
            "Refusing to remove non-socket path at \(path)"
        case let .socketAlreadyInUse(path):
            "Another Mewty instance is already listening at \(path)"
        case let .socketCreationFailed(code):
            "Failed to create AF_UNIX socket (errno \(code): \(String(cString: strerror(code))))"
        case let .bindFailed(path, code):
            "Failed to bind Unix socket at \(path) (errno \(code): \(String(cString: strerror(code))))"
        case let .listenFailed(code):
            "Failed to listen on Unix socket (errno \(code): \(String(cString: strerror(code))))"
        }
    }
}

/// Thread-safe in-process registry of currently listening `HookSocketServer` socket paths
/// so UI health checks never mistake a stale socket file on disk for an active listener.
private final class ActiveHookSocketRegistry: @unchecked Sendable {
    static let shared = ActiveHookSocketRegistry()

    private let lock = NSLock()
    private var tokensByPath: [String: Set<UInt64>] = [:]
    private var nextToken: UInt64 = 1

    func register(path: String) -> UInt64 {
        let key = PathUtils.normalize(path)
        lock.lock()
        defer { lock.unlock() }
        let token = nextToken
        nextToken &+= 1
        tokensByPath[key, default: []].insert(token)
        return token
    }

    func unregister(path: String, token: UInt64) {
        let key = PathUtils.normalize(path)
        lock.lock()
        defer { lock.unlock() }
        guard var tokens = tokensByPath[key] else { return }
        tokens.remove(token)
        if tokens.isEmpty {
            tokensByPath.removeValue(forKey: key)
        } else {
            tokensByPath[key] = tokens
        }
    }

    func isListening(at path: String) -> Bool {
        let key = PathUtils.normalize(path)
        lock.lock()
        defer { lock.unlock() }
        return !(tokensByPath[key]?.isEmpty ?? true)
    }

    func anyListeningPath(preferring preferred: String) -> String? {
        let preferredKey = PathUtils.normalize(preferred)
        lock.lock()
        defer { lock.unlock() }
        if !(tokensByPath[preferredKey]?.isEmpty ?? true) {
            return preferredKey
        }
        return tokensByPath.keys.sorted().first { !(tokensByPath[$0]?.isEmpty ?? true) }
    }
}

/// Non-blocking `AF_UNIX` `SOCK_STREAM` NDJSON server backed by `DispatchSourceRead` (kqueue).
/// Consumes 0% CPU when idle and delivers decoded `HookEvent` values on the MainActor
/// in strict FIFO order.
@MainActor
public final class HookSocketServer {
    public let socketPath: String
    public var onEvent: (@MainActor (HookEvent) -> Void)?

    public private(set) var isRunning = false

    private let ioQueue = DispatchQueue(label: "dev.mewty.hooks.socket", qos: .userInitiated)
    private var transport: SocketTransport?

    public nonisolated static func defaultSocketPath(uid: uid_t = getuid()) -> String {
        "/tmp/mewty-\(uid).sock"
    }

    /// Fallback per-process socket path used when another Mewty instance already owns
    /// `defaultSocketPath()`, allowing multi-instance execution without socket collisions.
    public nonisolated static func fallbackSocketPath(uid: uid_t = getuid(), pid: pid_t = getpid()) -> String {
        "/tmp/mewty-\(uid)-\(pid).sock"
    }

    /// Returns `true` when an active in-process `HookSocketServer` is currently listening
    /// at `path` (unlike `FileManager.fileExists`, ignores stale socket files left on disk).
    public nonisolated static func isListening(at path: String = HookSocketServer.defaultSocketPath()) -> Bool {
        ActiveHookSocketRegistry.shared.isListening(at: path)
    }

    /// Returns the active listening socket path for this process (preferring the default path),
    /// or `nil` when no in-process `HookSocketServer` is currently listening.
    public nonisolated static func activeListeningPath() -> String? {
        ActiveHookSocketRegistry.shared.anyListeningPath(preferring: defaultSocketPath())
    }

    public init(socketPath: String = HookSocketServer.defaultSocketPath()) {
        self.socketPath = socketPath
        QueueDispatch.mark(ioQueue)
    }

    deinit {
        transport?.stop()
    }

    public func start() throws {
        guard !isRunning else { return }

        let transport = SocketTransport(
            socketPath: socketPath,
            ioQueue: ioQueue
        ) { [weak self] event in
            // Dispatch onto the serial main queue rather than spawning unstructured Tasks so
            // rapid sequential events (e.g. `running` -> `idle`) always deliver in strict FIFO order.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.onEvent?(event)
                }
            }
        }
        try transport.start()
        self.transport = transport
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        transport?.stop()
        transport = nil
    }
}

// MARK: - Queue-Confined POSIX Transport

/// All mutable socket state lives exclusively on `ioQueue`.
private final class SocketTransport: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "HookSocketServer")
    private static let maxClientBufferBytes = 256 * 1024
    private static let readChunkSize = 4096

    private final class ClientState {
        let fd: Int32
        let source: any DispatchSourceRead
        var buffer = Data()
        var readOffset: Int = 0

        var unreadCount: Int {
            buffer.count - readOffset
        }

        init(fd: Int32, source: any DispatchSourceRead) {
            self.fd = fd
            self.source = source
        }
    }

    private let socketPath: String
    private let ioQueue: DispatchQueue
    private let onDecodedEvent: @Sendable (HookEvent) -> Void

    private var serverFD: Int32 = -1
    private var acceptSource: (any DispatchSourceRead)?
    private var clients: [Int32: ClientState] = [:]
    private var stopped = false
    private var registryToken: UInt64?
    private var boundIdentity: VnodeIdentity?

    init(
        socketPath: String,
        ioQueue: DispatchQueue,
        onDecodedEvent: @escaping @Sendable (HookEvent) -> Void
    ) {
        self.socketPath = socketPath
        self.ioQueue = ioQueue
        self.onDecodedEvent = onDecodedEvent
    }

    deinit {
        stop()
    }

    func start() throws {
        guard let targetAddr = Self.makeUnixAddress(for: socketPath) else {
            throw HookSocketError.pathTooLong(socketPath)
        }

        // Refuse to clobber non-sockets OR sockets with an actively listening process.
        try Self.validateExistingPathForBind(at: socketPath, address: targetAddr)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HookSocketError.socketCreationFailed(errno)
        }

        Self.configureSocketFlags(fd)

        // Bind inside a private 0o700 staging directory, chmod(0o600), listen, then atomically
        // publish with `renamex_np(..., RENAME_EXCL)` — completely avoiding process-global
        // `umask()` races while preventing concurrent startups from overwriting a live peer.
        let rawParentDir = (socketPath as NSString).deletingLastPathComponent
        let parentDir = rawParentDir.isEmpty ? "." : rawParentDir
        let stagingDir = "\(parentDir)/.m\(UUID().uuidString.prefix(6))"
        let stagingSockPath = "\(stagingDir)/s"

        var usedStagedBind = false
        if let stagingAddr = Self.makeUnixAddress(for: stagingSockPath),
           Darwin.mkdir(stagingDir, mode_t(0o700)) == 0
        {
            defer { _ = Darwin.rmdir(stagingDir) }
            // Ensure directory permissions are strictly 0o700 regardless of process umask.
            _ = Darwin.chmod(stagingDir, mode_t(0o700))

            var mutableStagingAddr = stagingAddr
            let bindResult = Self.bindSocket(fd: fd, address: &mutableStagingAddr)
            if bindResult == 0 {
                _ = Darwin.chmod(stagingSockPath, mode_t(0o600))
                guard Darwin.listen(fd, 64) == 0 else {
                    let code = errno
                    Darwin.close(fd)
                    _ = Darwin.unlink(stagingSockPath)
                    throw HookSocketError.listenFailed(code)
                }

                do {
                    try Self.publishStagedSocket(
                        from: stagingSockPath,
                        to: socketPath,
                        targetAddress: targetAddr
                    )
                } catch {
                    Darwin.close(fd)
                    _ = Darwin.unlink(stagingSockPath)
                    throw error
                }
                usedStagedBind = true
            } else {
                _ = Darwin.unlink(stagingSockPath)
            }
        }

        if !usedStagedBind {
            // Fallback when staging path cannot be created (e.g. very close to sun_path limit).
            try Self.removeStaleSocketIfSafe(at: socketPath, address: targetAddr)
            var mutableTargetAddr = targetAddr
            let bindResult = Self.bindSocket(fd: fd, address: &mutableTargetAddr)
            guard bindResult == 0 else {
                let code = errno
                Darwin.close(fd)
                throw HookSocketError.bindFailed(socketPath, code)
            }
            _ = Darwin.chmod(socketPath, mode_t(0o600))
            let fallbackIdentity = Self.lstatSocketIdentity(at: socketPath)
            guard Darwin.listen(fd, 64) == 0 else {
                let code = errno
                Darwin.close(fd)
                Self.unlinkSocketIfOwned(at: socketPath, expectedIdentity: fallbackIdentity)
                throw HookSocketError.listenFailed(code)
            }
        }

        let boundID = Self.lstatSocketIdentity(at: socketPath)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        let token = ActiveHookSocketRegistry.shared.register(path: socketPath)
        QueueDispatch.sync(on: ioQueue) {
            self.serverFD = fd
            self.acceptSource = source
            self.stopped = false
            self.registryToken = token
            self.boundIdentity = boundID
        }
        source.resume()
    }

    func stop() {
        let pathToRemove = socketPath
        var tokenToUnregister: UInt64?
        var shouldUnlink = false
        var expectedID: VnodeIdentity?

        QueueDispatch.sync(on: ioQueue) {
            guard !self.stopped else { return }
            self.stopped = true
            tokenToUnregister = self.registryToken
            self.registryToken = nil
            expectedID = self.boundIdentity
            self.boundIdentity = nil
            shouldUnlink = (self.acceptSource != nil || tokenToUnregister != nil)

            let activeClients = Array(self.clients.values)
            self.clients.removeAll()
            for client in activeClients {
                client.source.cancel()
            }

            if let source = self.acceptSource {
                self.acceptSource = nil
                self.serverFD = -1
                source.cancel()
            }
        }

        if let token = tokenToUnregister {
            ActiveHookSocketRegistry.shared.unregister(path: pathToRemove, token: token)
        }
        if shouldUnlink {
            Self.unlinkSocketIfOwned(at: pathToRemove, expectedIdentity: expectedID)
        }
    }

    private func acceptPendingConnections() {
        guard !stopped, serverFD >= 0 else { return }

        while true {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                if errno == EINTR {
                    continue
                }
                Self.logger.error("accept() failed with errno \(errno)")
                break
            }

            Self.configureSocketFlags(clientFD)
            let readSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: ioQueue)
            let state = ClientState(fd: clientFD, source: readSource)
            clients[clientFD] = state

            readSource.setEventHandler { [weak self] in
                self?.readFromClient(fd: clientFD)
            }
            readSource.setCancelHandler {
                Darwin.close(clientFD)
            }
            readSource.resume()
        }
    }

    private func readFromClient(fd: Int32) {
        guard let client = clients[fd] else { return }
        var chunk = [UInt8](repeating: 0, count: Self.readChunkSize)

        while true {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                client.buffer.append(contentsOf: chunk[0 ..< bytesRead])
                drainCompleteLines(from: client)

                if client.unreadCount > Self.maxClientBufferBytes {
                    Self.logger.warning("Dropping oversized hook client payload (> \(Self.maxClientBufferBytes) bytes)")
                    closeClient(fd: fd)
                    return
                }
            } else if bytesRead == 0 {
                // EOF: process any trailing JSON object that wasn't newline-terminated.
                flushRemainingBuffer(from: client)
                closeClient(fd: fd)
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                closeClient(fd: fd)
                return
            }
        }
    }

    private func drainCompleteLines(from client: ClientState) {
        let newline: UInt8 = 0x0A
        let base = client.buffer.startIndex
        let end = client.buffer.endIndex

        while base + client.readOffset < end {
            let searchStart = base + client.readOffset
            guard let nlIndex = client.buffer[searchStart ..< end].firstIndex(of: newline) else {
                break
            }
            let lineData = Data(client.buffer[searchStart ..< nlIndex])
            client.readOffset = (nlIndex - base) + 1
            dispatchLine(lineData)
        }

        // Single compaction pass after draining complete lines (avoids O(N^2) front-removal).
        if client.readOffset > 0 {
            if client.readOffset >= client.buffer.count {
                client.buffer.removeAll(keepingCapacity: client.buffer.count <= Self.readChunkSize * 2)
                client.readOffset = 0
            } else if client.readOffset >= Self.readChunkSize {
                client.buffer = Data(client.buffer[(base + client.readOffset) ..< end])
                client.readOffset = 0
            }
        }
    }

    private func flushRemainingBuffer(from client: ClientState) {
        guard client.unreadCount > 0 else { return }
        let base = client.buffer.startIndex
        let trailing = Data(client.buffer[(base + client.readOffset) ..< client.buffer.endIndex])
        client.buffer.removeAll(keepingCapacity: false)
        client.readOffset = 0
        dispatchLine(trailing)
    }

    private func dispatchLine(_ lineData: Data) {
        guard !lineData.isEmpty else { return }
        guard let event = HookEvent.decode(from: lineData) else {
            return
        }
        onDecodedEvent(event)
    }

    private func closeClient(fd: Int32) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        client.source.cancel()
    }

    private static func makeUnixAddress(for path: String) -> sockaddr_un? {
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

    private static func bindSocket(fd: Int32, address: inout sockaddr_un) -> Int32 {
        withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private static func isListenerAlive(at address: sockaddr_un) -> Bool {
        let probeFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else { return false }
        defer { Darwin.close(probeFD) }

        configureSocketFlags(probeFD)
        var mutableAddr = address
        let rc = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(probeFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 {
            return true
        }
        let err = errno
        return err == EINPROGRESS || err == EAGAIN || err == EWOULDBLOCK || err == EISCONN
    }

    private static func validateExistingPathForBind(at path: String, address: sockaddr_un) throws {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            throw HookSocketError.unsafeSocketPath(path)
        }
        if isListenerAlive(at: address) {
            throw HookSocketError.socketAlreadyInUse(path)
        }
    }

    private static func publishStagedSocket(
        from stagingPath: String,
        to targetPath: String,
        targetAddress: sockaddr_un
    ) throws {
        for attempt in 0 ..< 2 {
            if Darwin.renamex_np(stagingPath, targetPath, UInt32(RENAME_EXCL)) == 0 {
                return
            }
            let err = errno
            if err == EEXIST {
                // Re-validate existing entry: rejects live peers and non-sockets; unlinks only stale sockets.
                try validateExistingPathForBind(at: targetPath, address: targetAddress)
                guard attempt == 0 else {
                    throw HookSocketError.socketAlreadyInUse(targetPath)
                }
                var st = stat()
                if Darwin.lstat(targetPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK {
                    _ = Darwin.unlink(targetPath)
                }
                continue
            }
            throw HookSocketError.bindFailed(targetPath, err)
        }
        throw HookSocketError.socketAlreadyInUse(targetPath)
    }

    private static func removeStaleSocketIfSafe(at path: String, address: sockaddr_un) throws {
        try validateExistingPathForBind(at: path, address: address)
        var st = stat()
        if Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK {
            _ = Darwin.unlink(path)
        }
    }

    private static func lstatSocketIdentity(at path: String) -> VnodeIdentity? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
            return nil
        }
        return VnodeIdentity(stat: st)
    }

    /// Unlinks `path` ONLY when `lstat` confirms it is a Unix domain socket AND (when known)
    /// still matches this server's exact `(st_dev, st_ino)` so a shutting-down instance can
    /// never delete another live instance's socket.
    private static func unlinkSocketIfOwned(at path: String, expectedIdentity: VnodeIdentity?) {
        guard let currentIdentity = lstatSocketIdentity(at: path) else { return }
        if let expectedIdentity, currentIdentity != expectedIdentity {
            return
        }
        _ = Darwin.unlink(path)
    }

    private static func configureSocketFlags(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let fdFlags = Darwin.fcntl(fd, F_GETFD, 0)
        if fdFlags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
        }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )
    }
}

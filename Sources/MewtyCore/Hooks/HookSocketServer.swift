import Darwin
import Dispatch
import Foundation
import OSLog

public enum HookSocketError: Error, LocalizedError, Sendable {
    case pathTooLong(String)
    case unsafeSocketPath(String)
    case socketCreationFailed(Int32)
    case bindFailed(String, Int32)
    case listenFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case let .pathTooLong(path):
            "Unix socket path exceeds macOS sun_path limit: \(path)"
        case let .unsafeSocketPath(path):
            "Refusing to remove non-socket path at \(path)"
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
    private let ioQueueKey = DispatchSpecificKey<UInt8>()
    private var transport: SocketTransport?

    public nonisolated static func defaultSocketPath(uid: uid_t = getuid()) -> String {
        "/tmp/mewty-\(uid).sock"
    }

    /// Returns `true` when an active in-process `HookSocketServer` is currently listening
    /// at `path` (unlike `FileManager.fileExists`, ignores stale socket files left on disk).
    public nonisolated static func isListening(at path: String = HookSocketServer.defaultSocketPath()) -> Bool {
        ActiveHookSocketRegistry.shared.isListening(at: path)
    }

    public init(socketPath: String = HookSocketServer.defaultSocketPath()) {
        self.socketPath = socketPath
        ioQueue.setSpecific(key: ioQueueKey, value: 1)
    }

    deinit {
        transport?.stop()
    }

    public func start() throws {
        guard !isRunning else { return }

        let transport = SocketTransport(
            socketPath: socketPath,
            ioQueue: ioQueue,
            ioQueueKey: ioQueueKey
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
    private static let bindLock = NSLock()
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
    private let ioQueueKey: DispatchSpecificKey<UInt8>
    private let onDecodedEvent: @Sendable (HookEvent) -> Void

    private var serverFD: Int32 = -1
    private var acceptSource: (any DispatchSourceRead)?
    private var clients: [Int32: ClientState] = [:]
    private var stopped = false
    private var registryToken: UInt64?

    init(
        socketPath: String,
        ioQueue: DispatchQueue,
        ioQueueKey: DispatchSpecificKey<UInt8>,
        onDecodedEvent: @escaping @Sendable (HookEvent) -> Void
    ) {
        self.socketPath = socketPath
        self.ioQueue = ioQueue
        self.ioQueueKey = ioQueueKey
        self.onDecodedEvent = onDecodedEvent
    }

    deinit {
        stop()
    }

    func start() throws {
        var addr = sockaddr_un()
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathUTF8 = Array(socketPath.utf8)
        guard !pathUTF8.isEmpty, pathUTF8.count < maxPathLen else {
            throw HookSocketError.pathTooLong(socketPath)
        }

        // Only remove an existing entry if lstat confirms it is a Unix domain socket
        // (never unlink regular files, directories, or symlinks).
        try Self.removeExistingSocketIfSafe(at: socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HookSocketError.socketCreationFailed(errno)
        }

        Self.configureSocketFlags(fd)

        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathUTF8.enumerated() {
                raw[index] = byte
            }
        }

        // Restrict socket creation mode via umask(0o177) around bind() under a lock so the
        // socket is created owner-only (0o600) with no bind->chmod TOCTOU window.
        Self.bindLock.lock()
        let previousMask = Darwin.umask(0o177)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno
        _ = Darwin.umask(previousMask)
        Self.bindLock.unlock()

        guard bindResult == 0 else {
            Darwin.close(fd)
            throw HookSocketError.bindFailed(socketPath, bindErrno)
        }

        // Enforce owner-only permissions explicitly as defense in depth.
        _ = Darwin.chmod(socketPath, mode_t(0o600))

        guard Darwin.listen(fd, 64) == 0 else {
            let code = errno
            Darwin.close(fd)
            Self.unlinkSocketIfSafe(at: socketPath)
            throw HookSocketError.listenFailed(code)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        let token = ActiveHookSocketRegistry.shared.register(path: socketPath)
        onIOQueueSync {
            self.serverFD = fd
            self.acceptSource = source
            self.stopped = false
            self.registryToken = token
        }
        source.resume()
    }

    func stop() {
        let pathToRemove = socketPath
        var tokenToUnregister: UInt64?
        var shouldUnlink = false

        onIOQueueSync {
            guard !self.stopped else { return }
            self.stopped = true
            tokenToUnregister = self.registryToken
            self.registryToken = nil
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
            Self.unlinkSocketIfSafe(at: pathToRemove)
        }
    }

    private func onIOQueueSync(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: ioQueueKey) == 1 {
            body()
        } else {
            ioQueue.sync(execute: body)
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

    private static func removeExistingSocketIfSafe(at path: String) throws {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            throw HookSocketError.unsafeSocketPath(path)
        }
        _ = Darwin.unlink(path)
    }

    private static func unlinkSocketIfSafe(at path: String) {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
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

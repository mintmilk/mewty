import Darwin
import Dispatch
import Foundation
import OSLog

public enum HookSocketError: Error, LocalizedError, Sendable {
    case pathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(String, Int32)
    case listenFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case let .pathTooLong(path):
            "Unix socket path exceeds macOS sun_path limit: \(path)"
        case let .socketCreationFailed(code):
            "Failed to create AF_UNIX socket (errno \(code): \(String(cString: strerror(code))))"
        case let .bindFailed(path, code):
            "Failed to bind Unix socket at \(path) (errno \(code): \(String(cString: strerror(code))))"
        case let .listenFailed(code):
            "Failed to listen on Unix socket (errno \(code): \(String(cString: strerror(code))))"
        }
    }
}

/// Non-blocking `AF_UNIX` `SOCK_STREAM` NDJSON server backed by `DispatchSourceRead` (kqueue).
/// Consumes 0% CPU when idle and delivers decoded `HookEvent` values on the MainActor.
@MainActor
public final class HookSocketServer {
    public let socketPath: String
    public var onEvent: (@MainActor (HookEvent) -> Void)?

    public private(set) var isRunning = false

    private let ioQueue = DispatchQueue(label: "dev.mewty.hooks.socket", qos: .userInitiated)
    private var transport: SocketTransport?

    public static func defaultSocketPath(uid: uid_t = getuid()) -> String {
        "/tmp/mewty-\(uid).sock"
    }

    public init(socketPath: String = HookSocketServer.defaultSocketPath()) {
        self.socketPath = socketPath
    }

    deinit {
        transport?.stop()
    }

    public func start() throws {
        guard !isRunning else { return }

        let transport = SocketTransport(socketPath: socketPath, ioQueue: ioQueue) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.onEvent?(event)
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

    init(
        socketPath: String,
        ioQueue: DispatchQueue,
        onDecodedEvent: @escaping @Sendable (HookEvent) -> Void
    ) {
        self.socketPath = socketPath
        self.ioQueue = ioQueue
        self.onDecodedEvent = onDecodedEvent
    }

    func start() throws {
        var addr = sockaddr_un()
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathUTF8 = Array(socketPath.utf8)
        guard pathUTF8.count < maxPathLen else {
            throw HookSocketError.pathTooLong(socketPath)
        }

        // Clean up any stale socket left by a previous crash.
        Darwin.unlink(socketPath)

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

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw HookSocketError.bindFailed(socketPath, code)
        }

        // Restrict socket access to the current user only.
        Darwin.chmod(socketPath, mode_t(0o600))

        guard Darwin.listen(fd, 64) == 0 else {
            let code = errno
            Darwin.close(fd)
            Darwin.unlink(socketPath)
            throw HookSocketError.listenFailed(code)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        ioQueue.sync {
            self.serverFD = fd
            self.acceptSource = source
            self.stopped = false
        }
        source.resume()
    }

    func stop() {
        let pathToRemove = socketPath
        ioQueue.sync {
            guard !self.stopped else { return }
            self.stopped = true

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
        Darwin.unlink(pathToRemove)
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

                if client.buffer.count > Self.maxClientBufferBytes {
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
        while let nlIndex = client.buffer.firstIndex(of: newline) {
            let lineData = client.buffer[client.buffer.startIndex ..< nlIndex]
            let nextStart = client.buffer.index(after: nlIndex)
            client.buffer.removeSubrange(client.buffer.startIndex ..< nextStart)
            dispatchLine(Data(lineData))
        }
    }

    private func flushRemainingBuffer(from client: ClientState) {
        guard !client.buffer.isEmpty else { return }
        let trailing = client.buffer
        client.buffer.removeAll(keepingCapacity: false)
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

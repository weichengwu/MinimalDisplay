import Foundation
import Darwin

public enum ControlSocket {
    public static func url(in files: StateFiles = StateFiles()) -> URL {
        files.directory.appendingPathComponent("ctl.sock")
    }

    static func makeAddress(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else {
            throw DisplayFailure("控制套接字路径过长（超过 \(capacity - 1) 字节）：\(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() {
                raw[index] = byte
            }
        }
        return addr
    }

    static func configureSocket(_ fd: Int32, timeoutSeconds: TimeInterval) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let secs = Int(timeoutSeconds)
        let usecs = Int32((timeoutSeconds - Double(secs)) * 1_000_000)
        var tv = timeval(tv_sec: secs, tv_usec: usecs)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func readLine(from fd: Int32, maxBytes: Int = 1_048_576) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maxBytes {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                if let newline = chunk[0..<count].firstIndex(of: 0x0A) {
                    buffer.append(contentsOf: chunk[0..<newline])
                    return buffer
                }
                buffer.append(contentsOf: chunk[0..<count])
            } else if count == 0 {
                return buffer
            } else {
                let code = errno
                if code == EINTR { continue }
                throw DisplayFailure("控制通道读取失败：\(String(cString: strerror(code)))（\(code)）。")
            }
        }
        throw DisplayFailure("控制通道消息超过大小限制。")
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        var payload = data
        payload.append(0x0A)
        try payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < payload.count {
                let n = Darwin.write(fd, base.advanced(by: written), payload.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw DisplayFailure("控制通道写入失败：\(String(cString: strerror(code)))（\(code)）。")
                } else {
                    throw DisplayFailure("控制通道写入意外中止。")
                }
            }
        }
    }
}

public enum ControlClientError: LocalizedError, Equatable {
    case notRunning
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning:
            return "MinimalDisplay.app 未运行。"
        case .transport(let message):
            return message
        }
    }
}

public protocol ControlTransport {
    func send(_ request: ControlRequest, timeout: TimeInterval) throws -> ControlResponse
}

public final class ControlClient: ControlTransport {
    public let socketURL: URL

    public init(files: StateFiles = StateFiles()) {
        self.socketURL = ControlSocket.url(in: files)
    }

    public init(socketURL: URL) {
        self.socketURL = socketURL
    }

    public func send(_ request: ControlRequest, timeout: TimeInterval = 30) throws -> ControlResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ControlClientError.transport("无法创建控制套接字：\(String(cString: strerror(errno)))。")
        }
        defer { Darwin.close(fd) }
        ControlSocket.configureSocket(fd, timeoutSeconds: timeout)

        var addr: sockaddr_un
        do {
            addr = try ControlSocket.makeAddress(path: socketURL.path)
        } catch {
            throw ControlClientError.transport(error.localizedDescription)
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectResult != 0 {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED {
                throw ControlClientError.notRunning
            }
            throw ControlClientError.transport("无法连接 MinimalDisplay 控制通道：\(String(cString: strerror(code)))（\(code)）。")
        }

        do {
            let data = try JSONEncoder().encode(request)
            try ControlSocket.writeAll(data, to: fd)
            let responseData = try ControlSocket.readLine(from: fd)
            guard !responseData.isEmpty else {
                throw ControlClientError.transport("MinimalDisplay 控制通道未返回数据。")
            }
            return try JSONDecoder().decode(ControlResponse.self, from: responseData)
        } catch let error as ControlClientError {
            throw error
        } catch {
            throw ControlClientError.transport(error.localizedDescription)
        }
    }
}

public final class ControlServer {
    public typealias RequestHandler = (ControlRequest, @escaping (ControlResponse) -> Void) -> Void

    public let socketURL: URL
    private let handler: RequestHandler
    private let acceptQueue = DispatchQueue(label: "local.minimaldisplay.control.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "local.minimaldisplay.control.client", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var stopped = false

    public init(files: StateFiles = StateFiles(), handler: @escaping RequestHandler) {
        self.socketURL = ControlSocket.url(in: files)
        self.handler = handler
    }

    public init(socketURL: URL, handler: @escaping RequestHandler) {
        self.socketURL = socketURL
        self.handler = handler
    }

    public func start() throws {
        try FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = Darwin.unlink(socketURL.path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DisplayFailure("无法创建控制通道：\(String(cString: strerror(errno)))。")
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = try ControlSocket.makeAddress(path: socketURL.path)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw DisplayFailure("无法绑定控制通道：\(String(cString: strerror(code)))（\(code)）。")
        }
        _ = Darwin.chmod(socketURL.path, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketURL.path)
            throw DisplayFailure("无法监听控制通道：\(String(cString: strerror(code)))（\(code)）。")
        }

        stateLock.lock()
        listenFD = fd
        stopped = false
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    public func stop() {
        stateLock.lock()
        stopped = true
        let fd = listenFD
        listenFD = -1
        stateLock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        _ = Darwin.unlink(socketURL.path)
    }

    deinit {
        stop()
    }

    private func isStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private func acceptLoop(fd: Int32) {
        while !isStopped() {
            let clientFD = Darwin.accept(fd, nil, nil)
            if clientFD < 0 {
                let code = errno
                if code == EINTR { continue }
                if isStopped() || code == EBADF || code == EINVAL { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            clientQueue.async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(clientFD, &euid, &egid) == 0, euid == getuid() else {
            Darwin.close(clientFD)
            return
        }
        ControlSocket.configureSocket(clientFD, timeoutSeconds: 5)
        let request: ControlRequest
        do {
            let line = try ControlSocket.readLine(from: clientFD)
            request = try JSONDecoder().decode(ControlRequest.self, from: line)
        } catch {
            let failure = ControlResponse.failure("无法解析控制请求：\(error.localizedDescription)")
            if let data = try? JSONEncoder().encode(failure) {
                try? ControlSocket.writeAll(data, to: clientFD)
            }
            Darwin.close(clientFD)
            return
        }

        // Allow longer response write timeout for display transitions.
        ControlSocket.configureSocket(clientFD, timeoutSeconds: 30)
        var responded = false
        let responseLock = NSLock()
        handler(request) { response in
            responseLock.lock()
            guard !responded else {
                responseLock.unlock()
                return
            }
            responded = true
            responseLock.unlock()
            if let data = try? JSONEncoder().encode(response) {
                try? ControlSocket.writeAll(data, to: clientFD)
            }
            Darwin.close(clientFD)
        }
    }
}

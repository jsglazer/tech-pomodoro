#if os(macOS)
import Darwin
import Foundation
import TechPomodoroCore

/// The socket the Stream Deck plugin talks to: a Unix domain socket in the app's Application Support
/// folder, readable by this user only. A file socket rather than a localhost port, so no web page and
/// no other account on this Mac can reach it.
///
/// Every client gets the current status on connecting and again whenever it changes, so nothing polls.
@MainActor
public final class ControlServer {
    public struct SocketError: Error, CustomStringConvertible {
        public let description: String
    }

    private final class Client {
        let source: any DispatchSourceRead
        var buffer = Data()
        init(source: any DispatchSourceRead) { self.source = source }
    }

    /// A client sending this much without a newline is not the plugin.
    private static let maxLine = 1024

    private let path: String
    private let onCommand: (ControlCommand) -> Void
    private var listener: (any DispatchSourceRead)?
    private var clients: [Int32: Client] = [:]
    private var status = ControlStatus()

    public init(path: String, onCommand: @escaping (ControlCommand) -> Void) {
        self.path = path
        self.onCommand = onCommand
    }

    /// Takes over the path from any earlier run: a crash leaves the socket file behind.
    public func start() throws {
        guard listener == nil else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw SocketError(description: "socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.error("socket") }
        Self.configure(fd)
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        // Restricted before `listen`, so nothing can connect while the default mode applies.
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let error = Self.error("bind")
            close(fd)
            throw error
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept(from: fd) } }
        source.setCancelHandler { close(fd) }
        source.resume()
        listener = source
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        for fd in Array(clients.keys) { drop(fd) }
    }

    /// Sends `new` to every client if it differs from the last status.
    public func publish(_ new: ControlStatus) {
        guard new != status else { return }
        status = new
        guard !clients.isEmpty else { return }
        let line = new.line()
        for fd in Array(clients.keys) { send(line, to: fd) }
    }

    private func accept(from listenerFD: Int32) {
        let fd = Darwin.accept(listenerFD, nil, nil)
        guard fd >= 0 else { return }
        Self.configure(fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.read(from: fd) } }
        source.setCancelHandler { close(fd) }
        clients[fd] = Client(source: source)
        source.resume()
        send(status.line(), to: fd)
    }

    private func read(from fd: Int32) {
        guard let client = clients[fd] else { return }
        var chunk = [UInt8](repeating: 0, count: 1024)
        let count = Darwin.read(fd, &chunk, chunk.count)
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else { return drop(fd) }
        client.buffer.append(contentsOf: chunk[0..<count])
        while let newline = client.buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let word = String(decoding: client.buffer[..<newline], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            client.buffer = Data(client.buffer[(newline + 1)...])
            if let command = ControlCommand(rawValue: word) { onCommand(command) }
        }
        if client.buffer.count > Self.maxLine { drop(fd) }
    }

    /// A line is far smaller than the socket buffer, so a short write means the client stopped reading;
    /// it is dropped and may connect again.
    private func send(_ line: Data, to fd: Int32) {
        let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written != line.count { drop(fd) }
    }

    private func drop(_ fd: Int32) {
        clients.removeValue(forKey: fd)?.source.cancel()
    }

    private static func configure(_ fd: Int32) {
        var on: Int32 = 1
        // A client that went away must be an error from `write`, not a SIGPIPE that kills the app.
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    private static func error(_ call: String) -> SocketError {
        SocketError(description: "\(call): \(String(cString: strerror(errno)))")
    }
}
#endif

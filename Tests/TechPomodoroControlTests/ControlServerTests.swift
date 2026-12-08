import Darwin
import Foundation
import Testing
import TechPomodoroControl
import TechPomodoroCore

@Suite("The Stream Deck socket", .serialized)
@MainActor
struct ControlServerTests {
    private final class Box { var commands: [ControlCommand] = [] }

    private let path = "/tmp/tp-\(UUID().uuidString.prefix(8)).sock"

    private func connect() throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(result == 0)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        return fd
    }

    /// Lets the main queue run until `done`, for at most two seconds.
    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }

    private func readLine(_ fd: Int32) async throws -> ControlStatus {
        var data = Data()
        try await wait {
            var chunk = [UInt8](repeating: 0, count: 1024)
            let count = read(fd, &chunk, chunk.count)
            if count > 0 { data.append(contentsOf: chunk[0..<count]) }
            return data.last == UInt8(ascii: "\n")
        }
        return try JSONDecoder().decode(ControlStatus.self, from: data)
    }

    @Test("Sends the status on connect and on change, and passes on only known commands")
    func roundTrip() async throws {
        let box = Box()
        let server = ControlServer(path: path) { box.commands.append($0) }
        // A file left by a crashed run is replaced.
        FileManager.default.createFile(atPath: path, contents: nil)
        try server.start()
        defer { server.stop(); unlink(path) }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let fd = try connect()
        #expect(try await readLine(fd) == ControlStatus())
        let next = ControlStatus(source: .timer, phase: "Work", remainingMinutes: 12)
        server.publish(next)
        #expect(try await readLine(fd) == next)

        let text = "pause\nquit\nresume\n"
        #expect(write(fd, text, text.utf8.count) == text.utf8.count)
        try await wait { box.commands.count == 2 }
        #expect(box.commands == [.pause, .resume])
        close(fd)

        // A client that has gone must not take the app down, nor stop the next one.
        server.publish(ControlStatus())
        server.publish(next)
        let again = try connect()
        #expect(try await readLine(again) == next)
        close(again)
    }
}

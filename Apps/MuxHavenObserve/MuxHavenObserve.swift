import Foundation
import MuxHavenCore
import MuxHavenHost
#if canImport(Darwin)
import Darwin

/// No arguments, namespace overrides, Host startup or arbitrary RPC forwarding.
@main
enum MuxHavenObserve {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        guard CommandLine.arguments.count == 1 else { fail(); return }
        do {
            let paths = try HostServicePaths.current(
                namespace: HostReadOnlyBridge.defaultNamespace)
            let bridge = HostReadOnlyBridge(paths: paths)
            do {
                while let frame = try readFrame() {
                    let request = try SSHObservationFraming.decode(SSHObservationRequest.self, from: frame)
                    let response = await bridge.respond(to: request)
                    try writeFrame(SSHObservationFraming.encode(response))
                    if case .failure = response.body { break }
                }
            } catch {
                // Never print remote payloads, decoder errors or terminal text.
                fail()
            }
            await bridge.close()
        } catch { fail() }
    }

    private static func fail() {
        FileHandle.standardError.write(Data("muxhaven-observe: observation unavailable\n".utf8))
    }

    private static func wait(_ fd: Int32, events: Int16, until deadline: Date) throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw HostReadOnlyBridgeError.requestTimedOut }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32(min(remaining * 1000 + 1, 120_000)))
            if result < 0, errno == EINTR { continue }
            guard result > 0, descriptor.revents & (events | Int16(POLLHUP)) != 0 else {
                throw HostReadOnlyBridgeError.hostUnavailable
            }
            return
        }
    }

    private static func readExactly(_ count: Int, input: Int32, until deadline: Date, allowEOF: Bool = false) throws -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: min(count, 65_536))
        while result.count < count {
            try wait(input, events: Int16(POLLIN), until: deadline)
            let received = Darwin.read(input, &buffer, min(buffer.count, count - result.count))
            if received < 0, errno == EINTR { continue }
            if received == 0, result.isEmpty, allowEOF { return nil }
            guard received > 0 else { throw SSHObservationWireError.malformedFrame }
            result.append(contentsOf: buffer.prefix(received))
        }
        return result
    }

    static func readFrame(input: Int32 = STDIN_FILENO, timeout: TimeInterval = 8) throws -> Data? {
        // Idle connections expire; a partially supplied frame has a shorter hard deadline.
        guard let first = try readExactly(1, input: input, until: Date().addingTimeInterval(120), allowEOF: true) else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        guard let rest = try readExactly(3, input: input, until: deadline) else { throw SSHObservationWireError.malformedFrame }
        let header = first + rest
        let count = try SSHObservationFraming.bodyLength(fromHeader: header)
        guard let body = try readExactly(count, input: input, until: deadline) else { throw SSHObservationWireError.malformedFrame }
        return header + body
    }

    static func writeFrame(_ frame: Data, output: Int32 = STDOUT_FILENO, timeout: TimeInterval = 8) throws {
        // Nonblocking writes plus poll bound slow consumers without queueing more replies.
        let flags = fcntl(output, F_GETFL)
        guard flags >= 0, fcntl(output, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw HostReadOnlyBridgeError.hostUnavailable
        }
        let deadline = Date().addingTimeInterval(timeout)
        try frame.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try wait(output, events: Int16(POLLOUT), until: deadline)
                let sent = Darwin.write(output, base.advanced(by: offset), min(65_536, bytes.count - offset))
                if sent < 0, errno == EINTR || errno == EAGAIN { continue }
                guard sent > 0 else { throw HostReadOnlyBridgeError.hostUnavailable }
                offset += sent
            }
        }
    }
}
#else
@main enum MuxHavenObserve {
    static func main() { FileHandle.standardError.write(Data("muxhaven-observe: macOS required\n".utf8)) }
}
#endif

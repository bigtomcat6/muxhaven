import Foundation
@testable import MuxHavenIngress
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private func openPortTestSocket() throws -> Int32 {
    #if canImport(Darwin)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    let error = errno
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
    return fd
}

@discardableResult
private func closePortTestSocket(_ fd: Int32) -> Int32 {
    let result = close(fd)
    let error = errno
    #expect(result == 0, "Owned close failed: errno \(error)")
    return result
}

private func expectNotListening(_ fd: Int32) {
    // Darwin exposes SO_ACCEPTCONN but rejects the query with ENOPROTOOPT.
    let flags = fcntl(fd, F_GETFL)
    let flagsError = errno
    #expect(flags >= 0, "F_GETFL failed: errno \(flagsError)")
    guard flags >= 0 else { return }
    let nonblocking = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    let modeError = errno
    #expect(nonblocking == 0, "F_SETFL failed: errno \(modeError)")
    guard nonblocking == 0 else { return }
    let accepted = accept(fd, nil, nil)
    let acceptError = errno
    if accepted >= 0 { closePortTestSocket(accepted) }
    #expect(accepted == -1)
    #expect(acceptError == EINVAL, "A non-listening socket must reject accept: errno \(acceptError)")
}

@Suite("Standalone loopback port selection")
struct LoopbackPortTests {
    @Test func returnsValidEphemeralPort() throws {
        let port = try LoopbackPort.reserve()
        #expect((1...65_535).contains(port))
    }

    @Test func closesOwnedSocketBeforeReturnEvenWhenAnotherOwnerHoldsReturnedPort() throws {
        let owned = try openPortTestSocket()
        var closes: [Int32] = []
        defer { if closes.isEmpty { closePortTestSocket(owned) } }
        let contender = try openPortTestSocket()
        defer { closePortTestSocket(contender) }
        var otherOwner: Int32 = -1
        defer { if otherOwner >= 0 { closePortTestSocket(otherOwner) } }
        var address = sockaddr_in()
        var returned = false
        let port = try LoopbackPort.select(makeSocket: { owned }, closeSocket: { fd in
            #expect(!returned)
            #expect(fd == owned)
            expectNotListening(fd)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            let nameError = errno
            #expect(result == 0, "getsockname failed: errno \(nameError)")
            // Transfer a reference before close: no unowned-port gap or scheduling assumption.
            otherOwner = dup(fd)
            let dupError = errno
            #expect(otherOwner >= 0, "dup failed: errno \(dupError)")
            closes.append(fd)
            return closePortTestSocket(fd)
        })
        returned = true
        #expect(closes == [owned])
        try #require(otherOwner >= 0)
        #expect(otherOwner != owned && otherOwner != contender && owned != contender)
        #expect(address.sin_family == sa_family_t(AF_INET))
        #expect(address.sin_addr.s_addr == UInt32(0x7f000001).bigEndian)
        #expect(Int(UInt16(bigEndian: address.sin_port)) == port)
        #expect((1...65_535).contains(port))
        expectNotListening(otherOwner)
        let rebound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(contender, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let rebindError = errno
        #expect(rebound == -1)
        #expect(rebindError == EADDRINUSE)
        // The failed rebind is required, not waived; real close(owned)==0 above proves cleanup.
    }

    @Test func socketCreationFailureDoesNotCloseAnUnownedDescriptor() throws {
        let unrelated = try openPortTestSocket()
        defer { closePortTestSocket(unrelated) }
        var closes: [Int32] = []
        var operations: [String] = []
        do {
            _ = try LoopbackPort.select(makeSocket: { errno = EMFILE; return -1 },
                bindSocket: { _, _, _ in operations.append("bind"); return -1 },
                readAddress: { _, _, _ in operations.append("name"); return -1 },
                closeSocket: { closes.append($0); return -1 })
            Issue.record("Expected socket creation failure")
        } catch let error as POSIXError {
            #expect(error.code == .EMFILE)
        }
        #expect(closes.isEmpty)
        #expect(operations.isEmpty)
        let flags = fcntl(unrelated, F_GETFD)
        let error = errno
        #expect(flags >= 0, "Unrelated owned descriptor invalid: errno \(error)")
    }

    @Test(arguments: [true, false])
    func errorsCloseExactlyTheOwnedSocketOnceAndPreserveErrno(failBind: Bool) throws {
        let owned = try openPortTestSocket()
        var closes: [Int32] = []
        defer { if closes.isEmpty { closePortTestSocket(owned) } }
        let unrelated = try openPortTestSocket()
        defer { closePortTestSocket(unrelated) }
        var operations: [String] = []
        var returned = false
        do {
            _ = try LoopbackPort.select(makeSocket: { owned }, bindSocket: { fd, address, length in
                operations.append("bind")
                #expect(fd == owned)
                if failBind { errno = EACCES; return -1 }
                return bind(fd, address, length)
            }, readAddress: { fd, _, _ in
                operations.append("name")
                #expect(fd == owned)
                errno = ENOBUFS
                return -1
            }, closeSocket: { fd in
                #expect(!returned)
                #expect(fd == owned && fd != unrelated)
                expectNotListening(fd)
                closes.append(fd)
                let result = closePortTestSocket(fd)
                errno = EBADF // Cleanup must not replace the operation's captured error.
                return result
            })
            Issue.record("Expected injected operation failure")
        } catch let error as POSIXError {
            #expect(error.code == (failBind ? .EACCES : .ENOBUFS))
        }
        returned = true
        #expect(closes == [owned])
        #expect(operations == (failBind ? ["bind"] : ["bind", "name"]))
        let flags = fcntl(unrelated, F_GETFD)
        let error = errno
        #expect(flags >= 0, "Unrelated owned descriptor invalid: errno \(error)")
    }
}

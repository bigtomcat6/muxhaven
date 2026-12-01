#if canImport(Darwin)
import Foundation
import Dispatch
import Darwin
import MuxHavenCore

/// The observer holds only an immutable Dispatch source; cancellation is thread safe.
/// It observes borrowed processes and never signals or reaps them.
final class OpenCodeClientProcess: @unchecked Sendable {
    private let source: DispatchSourceProcess
    private init(source: DispatchSourceProcess) { self.source = source }
    func cancel() { source.cancel() }
    deinit { source.cancel() }

    static func identity(ofPeer descriptor: Int32) throws -> OpenCodeServiceClientIdentity {
        var pid: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { throw OpenCodeServiceError.invalidRequest }
        return try identity(of: pid)
    }

    static func identity(of pid: Int32) throws -> OpenCodeServiceClientIdentity {
        let info = try information(pid)
        return .init(pid: pid, startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec)
    }

    static func observeExit(of identity: OpenCodeServiceClientIdentity, onExit: @escaping @Sendable () -> Void) throws -> OpenCodeClientProcess {
        guard try self.identity(of: identity.pid) == identity else { throw OpenCodeServiceError.invalidRequest }
        let source = DispatchSource.makeProcessSource(identifier: identity.pid, eventMask: .exit, queue: .global())
        source.setEventHandler(handler: onExit); source.resume()
        do { guard try self.identity(of: identity.pid) == identity else { throw OpenCodeServiceError.invalidRequest } }
        catch { source.cancel(); throw error }
        return .init(source: source)
    }

    static func isDescendant(_ child: OpenCodeServiceClientIdentity, of ancestor: OpenCodeServiceClientIdentity) -> Bool {
        guard (try? identity(of: child.pid)) == child, (try? identity(of: ancestor.pid)) == ancestor else { return false }
        var current = child.pid, visited: Set<Int32> = []
        for _ in 0..<64 {
            if current == ancestor.pid { return true }
            guard current > 1, visited.insert(current).inserted, let info = try? information(current) else { return false }
            current = Int32(info.pbi_ppid)
        }
        return false
    }

    private static func information(_ pid: Int32) throws -> proc_bsdinfo {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == geteuid(),
              info.pbi_status != SZOMB else { throw OpenCodeServiceError.invalidRequest }
        return info
    }
}
#endif

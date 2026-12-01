import Foundation
import Dispatch
import Darwin
import MuxHavenCore
import MuxHavenHost

@main struct BenchmarkHost {
    static func main() async {
        do {
            let root = URL(fileURLWithPath:CommandLine.arguments[1]), namespace = CommandLine.arguments[2]
            let paths = try HostServicePaths(namespace:namespace,base:root)
            let host = try PersistentTerminalHost(local:LocalTerminalHost(configuration:HostConfiguration(runtimeBase:root)),store:SessionStore(directory:root.appendingPathComponent("catalogue")))
            let server = HostRPCServer(host:host,paths:paths,onIdleStop:{ exit(0) })
            try server.start()
            signal(SIGUSR1,SIG_IGN)
            let sampling = DispatchSource.makeSignalSource(signal:SIGUSR1,queue:.global(qos:.utility))
            sampling.setEventHandler { @Sendable in
                do { try JSONSerialization.data(withJSONObject:BenchmarkMetrics.snapshot()).write(to:root.appendingPathComponent("host-metrics.json"),options:.atomic) }
                catch { FileHandle.standardError.write(Data("Host metric write failed\n".utf8)) }
            }
            sampling.activate()
            try JSONEncoder().encode(await host.runtimeInfo()).write(to:root.appendingPathComponent("host-identity.json"),options:.atomic)
            while !Task.isCancelled { try await Task.sleep(for:.seconds(3600)) }
            withExtendedLifetime((sampling,server)) {}
        } catch { FileHandle.standardError.write(Data("Owned Host failed: \(error)\n".utf8));exit(1) }
    }
}

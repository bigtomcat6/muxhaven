import Foundation
import Darwin
import MuxHavenCore
import MuxHavenHost

@main struct BenchmarkControl {
    static func main() async {
        do {
            let root = URL(fileURLWithPath:CommandLine.arguments[1]), namespace = CommandLine.arguments[2], command = CommandLine.arguments[3]
            let host = RemoteTerminalHost(paths:try HostServicePaths(namespace:namespace,base:root))
            if command == "seed" {
                let raw = try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("condition.json"))) as! [String:Any]
                let count = raw["sessions"] as! Int, columns = raw["columns"] as! Int, rows = raw["rows"] as! Int
                var sessions:[TerminalSession] = []
                for index in 0..<count {
                    var spec = TerminalLaunchSpec(executable:"/usr/bin/python3",arguments:["-u",root.appendingPathComponent("workload.py").path,index == 0 ? "busy" : "idle",String(columns)],environment:["HOME":root.appendingPathComponent("home").path],workingDirectory:root.appendingPathComponent("repo").path,title:"Synthetic \(index)",harness:.shell,columns:columns,rows:rows)
                    spec.shellIntegrationEnabled = false
                    sessions.append(try await host.create(spec))
                }
                try JSONEncoder().encode(sessions).write(to:root.appendingPathComponent("seed.json"),options:.atomic)
            } else if command == "cleanup" {
                let ids = await host.sessions().filter { $0.process.isLive }.map(\.id)
                if !ids.isEmpty { try await host.terminateForQuit(ids) }
                let until = ContinuousClock.now + .seconds(10)
                while await host.sessions().contains(where:{$0.process.isLive}),ContinuousClock.now < until { try await Task.sleep(for:.milliseconds(20)) }
                guard await host.sessions().allSatisfy({!$0.process.isLive}) else { throw TerminalHostError.stillRunning }
                try await host.stopIfIdle()
            }
            await host.disconnect()
        } catch { FileHandle.standardError.write(Data("Owned control failed: \(error)\n".utf8));exit(1) }
    }
}

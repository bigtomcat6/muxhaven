import Foundation
import Darwin

/// Benchmark-only bounded counters; every field is protected by the lock.
public final class BenchmarkMetrics: @unchecked Sendable {
    private static let instance = BenchmarkMetrics()
    private let lock = NSLock()
    private var values: [String:Int] = [:]
    public static func mark(_ name: String) { instance.lock.withLock { instance.values[name,default:0] += 1 } }
    public static func snapshot() -> [String:Any] {
        var usage = rusage(); getrusage(RUSAGE_SELF,&usage)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size/MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to:&info) { pointer in
            pointer.withMemoryRebound(to:integer_t.self,capacity:Int(count)) { task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&count) }
        }
        return ["pid":getpid(),"uptime":ProcessInfo.processInfo.systemUptime,
                "cpu_seconds":Double(usage.ru_utime.tv_sec+usage.ru_stime.tv_sec)+Double(usage.ru_utime.tv_usec+usage.ru_stime.tv_usec)/1e6,
                "footprint":status == KERN_SUCCESS ? info.phys_footprint : 0,
                "thermal":ProcessInfo.processInfo.thermalState.rawValue,"lowPower":ProcessInfo.processInfo.isLowPowerModeEnabled,
                "counts":instance.lock.withLock { instance.values }]
    }
}

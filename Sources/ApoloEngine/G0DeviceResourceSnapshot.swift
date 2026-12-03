import Darwin
import Foundation

/// Diagnostic only: whole-process counters, never invoked by a render callback.
/// No sampling timer, process enumeration, identifiers or new disk writer.
struct G0DeviceResourceSnapshot {
    let uptimeMs: UInt64
    let userCPUUs: Int64?
    let systemCPUUs: Int64?
    let residentBytes: UInt64?
    let peakResidentBytes: Int64?
    let thermal: String

    static func capture() -> Self {
        var usage = rusage()
        let validUsage = getrusage(RUSAGE_SELF, &usage) == 0
        func microseconds(_ value: timeval) -> Int64 {
            Int64(value.tv_sec) * 1_000_000 + Int64(value.tv_usec)
        }

        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let expectedCount = count
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(expectedCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        return Self(
            uptimeMs: DispatchTime.now().uptimeNanoseconds / 1_000_000,
            userCPUUs: validUsage ? microseconds(usage.ru_utime) : nil,
            systemCPUUs: validUsage ? microseconds(usage.ru_stime) : nil,
            residentBytes: result == KERN_SUCCESS && count >= expectedCount ? UInt64(info.resident_size) : nil,
            peakResidentBytes: validUsage ? Int64(usage.ru_maxrss) : nil,
            thermal: thermal
        )
    }

    var fields: String {
        func field<T>(_ value: T?) -> String { value.map { String(describing: $0) } ?? "unavailable" }
        return "uptimeMs=\(uptimeMs) userCPUUs=\(field(userCPUUs)) systemCPUUs=\(field(systemCPUUs)) "
            + "residentBytes=\(field(residentBytes)) peakResidentBytes=\(field(peakResidentBytes)) thermal=\(thermal)"
    }
}

import Darwin
import Foundation

func estimatedFreeRAM() -> Int64? {
    guard let stats = vmStatistics() else { return nil }
    return availableRAM(stats, physical: Int64(ProcessInfo.processInfo.physicalMemory), pageSize: Int64(vm_kernel_page_size))
}

func availableRAM(_ stats: vm_statistics64_data_t, physical: Int64, pageSize: Int64) -> Int64 {
    let occupied = Int64(stats.wire_count) + Int64(stats.active_count) + Int64(stats.compressor_page_count)
    return max(0, physical - occupied * pageSize)
}

func memorySnapshot() -> [Int64] {
    guard let stats = vmStatistics() else { return [] }
    return [stats.wire_count, stats.active_count, stats.compressor_page_count, stats.free_count]
        .map { Int64($0) * Int64(vm_kernel_page_size) }
}

private func vmStatistics() -> vm_statistics64_data_t? {
    var stats = vm_statistics64_data_t()
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    var length = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
    let code = withUnsafeMutablePointer(to: &stats) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(length)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &length)
        }
    }
    guard code == KERN_SUCCESS, Int(length) * MemoryLayout<integer_t>.size >= MemoryLayout.size(ofValue: stats)
    else { return nil }
    return stats
}

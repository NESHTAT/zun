import Darwin
import Foundation

func estimatedFreeRAM() -> Int64? {
    guard let stats = vmStatistics() else { return nil }
    return availableRAM(stats, physical: Int64(ProcessInfo.processInfo.physicalMemory), pageSize: Int64(vm_kernel_page_size))
}

func availableRAM(_ stats: vm_statistics64_data_t, physical: Int64, pageSize: Int64) -> Int64 {
    // Match Workspace's vm_stat estimate. Mach includes speculative pages
    // in free_count, while vm_stat reports them separately.
    let speculative = Int64(stats.speculative_count)
    let free = Int64(stats.free_count) - speculative
    let inactive = Int64(stats.inactive_count) + speculative
    let pages = free + min(inactive, Int64(stats.external_page_count))
    guard free >= 0, pageSize > 0, pages <= physical / pageSize else { return 0 }
    return pages * pageSize
}

func memorySnapshot() -> [Int64] {
    guard let stats = vmStatistics() else { return [] }
    let page = Int64(vm_kernel_page_size)
    let available = availableRAM(stats, physical: Int64(ProcessInfo.processInfo.physicalMemory), pageSize: page)
    return [Int64(stats.wire_count) * page, Int64(stats.active_count) * page,
            Int64(stats.compressor_page_count) * page, available]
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

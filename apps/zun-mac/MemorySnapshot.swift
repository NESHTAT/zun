import Darwin
import Foundation

func estimatedFreeRAM() -> Int64? {
    let counts = memorySnapshot()
    guard counts.count == 4 else { return nil }
    return max(0, Int64(ProcessInfo.processInfo.physicalMemory) - counts.prefix(3).reduce(0, +))
}

func memorySnapshot() -> [Int64] {
    var stats = vm_statistics64_data_t()
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    var length = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
    let code = withUnsafeMutablePointer(to: &stats) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(length)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &length)
        }
    }
    guard code == KERN_SUCCESS else { return [] }
    return [stats.wire_count, stats.active_count, stats.compressor_page_count, stats.free_count]
        .map { Int64($0) * Int64(vm_kernel_page_size) }
}

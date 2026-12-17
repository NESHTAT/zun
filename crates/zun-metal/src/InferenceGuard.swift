import Foundation
import Darwin
import IOKit

// Read-only AppleSMC telemetry. Fail closed if this Mac does not expose
// the expected floating-point sensors. Never change power or fan controls.
final class InferenceGuard {
    enum Failure: Error { case sensors, temperature, cooldown, pressure, swap, memory }
    private var connection: io_connect_t = 0
    private var requests: [[UInt8]] = []
    private var nextSample: UInt64 = 0

    static func memory() throws {
        var swap = xsw_usage()
        var size = MemoryLayout.size(ofValue: swap)
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0,
              swap.xsu_used == 0 else { throw Failure.swap }
        var level: Int32 = 0
        size = MemoryLayout.size(ofValue: level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
              level == 1 else { throw Failure.pressure }
    }

    init() throws {
        try Self.memory()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw Failure.sensors }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == 0 else { throw Failure.sensors }
        for key in ["Tp00", "Tp04", "Tp0m", "Tg0a"] {
            var input = [UInt8](repeating: 0, count: 80)
            input[0..<4] = ArraySlice(key.utf8.reversed())
            input[42] = 9
            let info = try read(input)
            guard info[28..<32].elementsEqual([4,0,0,0]),
                  info[32..<36].reversed().elementsEqual("flt ".utf8) else { throw Failure.sensors }
            input[28..<40] = info[28..<40]
            input[42] = 5
            requests.append(input)
        }
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    private func read(_ bytes: [UInt8]) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: 80)
        var size = result.count
        let status = bytes.withUnsafeBytes { input in
            result.withUnsafeMutableBytes { output in
                IOConnectCallStructMethod(connection, 2, input.baseAddress, input.count, output.baseAddress, &size)
            }
        }
        guard status == 0, size == 80, result[40] == 0 else { throw Failure.sensors }
        return result
    }

    private func sample() throws -> Float {
        try Self.memory()
        var hottest: Float = 0
        for request in requests {
            let value = try read(request).withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 48, as: Float.self) }
            guard value > 0, value < 125 else { throw Failure.sensors }
            hottest = max(hottest, value)
        }
        return hottest
    }

    // A warm reading resets the streak. Only the preflight may wait:
    // memory, telemetry and hard temperature failures stop immediately.
    static func awaitCool(read: () throws -> Float, wait: () -> Void) throws {
        var consecutive = 0
        for i in 0...60 {
            if i != 0 { wait() }
            let temperature = try read()
            guard temperature < 80 else { throw Failure.temperature }
            consecutive = temperature < 55 ? consecutive + 1 : 0
            if consecutive == 5 { return }
        }
        throw Failure.cooldown
    }

    func start() throws {
        try Self.awaitCool(read: sample, wait: { Thread.sleep(forTimeInterval: 1) })
    }

    func step() throws {
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= nextSample {
            guard try sample() < 80 else { throw Failure.temperature }
            nextSample = now + 50_000_000
        }
    }
}

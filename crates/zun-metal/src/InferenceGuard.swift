import Foundation
import Darwin
import IOKit

// Read-only AppleSMC telemetry. Only adaptive sessions with a separate
// macOS thermal gate can operate without the model-specific SMC keys.
final class InferenceGuard {
    enum Failure: Error { case sensors, temperature, cooldown, thermalTimeout, pressure, swap, swapLimit, swapGrowth, swapSensor, memory, reserve, thermalState }
    final class MemoryGate {
        let stableSwap: Bool
        private(set) var previous: UInt64?

        private let adaptive: ((Int32) throws -> Void)?
        init(stableSwap: Bool = false) {
            self.stableSwap = stableSwap
            adaptive = nil
        }
        init(adaptive: @escaping (Int32) throws -> Void) {
            stableSwap = false
            self.adaptive = adaptive
        }

        func observe(used: UInt64, pressure: Int32) throws {
            if let adaptive { return try adaptive(pressure) }
            guard pressure == 1 else { throw Failure.pressure }
            if !stableSwap && used != 0 { throw Failure.swap }
            if let previous, used > previous { throw Failure.swapGrowth }
            guard used <= 512 << 20 else { throw Failure.swapLimit }
            previous = used
        }

        func check() throws {
            var level: Int32 = 0
            var size = MemoryLayout.size(ofValue: level)
            guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
                  size == MemoryLayout<Int32>.size else { throw Failure.pressure }
            if let adaptive { return try adaptive(level) }
            var swap = xsw_usage()
            size = MemoryLayout.size(ofValue: swap)
            guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0,
                  size == MemoryLayout<xsw_usage>.size else { throw Failure.swapSensor }
            try observe(used: swap.xsu_used, pressure: level)
        }

        // Adaptive sessions require a continuous cool window, independent of swap.
        var cooldownBaseline: UInt64? { adaptive == nil ? previous : 0 }
        fileprivate var adaptiveSession: Bool { adaptive != nil }
    }

    private let memory: MemoryGate
    private var connection: io_connect_t = 0
    private var requests: [[UInt8]] = []
    private var gpuIndex: Int?
    struct GPUReadings {
        private var latest: (Float, ContinuousClock.Instant)?
        func recent(at now: ContinuousClock.Instant = .now) -> Float? {
            guard let (value, date) = latest, now >= date, date.duration(to: now) <= .seconds(5) else { return nil }
            return value
        }
        private(set) var sessionPeak: Float?
        private(set) var turnPeak: Float?

        mutating func beginTurn() { turnPeak = nil }
        mutating func record(_ temperature: Float?) {
            guard let temperature, temperature > 0, temperature < 125 else { latest = nil; return }
            latest = (temperature, .now)
            sessionPeak = max(sessionPeak ?? temperature, temperature)
            turnPeak = max(turnPeak ?? temperature, temperature)
        }
    }
    private(set) var gpu = GPUReadings()
    func beginTurn() { gpu.beginTurn() }
    private(set) var pacing = Pacing()

    private let gpuLimit: Float
    init(memory: MemoryGate, gpuLimit: Float = 80) throws {
        self.gpuLimit = gpuLimit
        self.memory = memory
        try memory.check()
        do { try connectSensors() }
        catch Failure.sensors where memory.adaptiveSession { return }
    }

    private func connectSensors() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw Failure.sensors }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == 0 else { throw Failure.sensors }
        for key in ["Tp00", "Tp04", "Tp0m", "Tg0a"] {
            var input = [UInt8](repeating: 0, count: 80)
            input[0..<4] = ArraySlice(key.utf8.reversed())
            input[42] = 9
            guard let info = try? read(input, decode: { Array($0) }), info[28..<32].elementsEqual([4,0,0,0]),
                  info[32..<36].reversed().elementsEqual("flt ".utf8) else {
                if memory.adaptiveSession { continue }
                throw Failure.sensors
            }
            input[28..<40] = info[28..<40]
            input[42] = 5
            // Adaptive sessions may have skipped one or more CPU keys.
            if key == "Tg0a" { gpuIndex = requests.count }
            requests.append(input)
        }
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    // Decode the fixed-size SMC reply in place. Never reuse a previous sample
    // when the driver reports an error or returns a short response.
    private func read<T>(_ bytes: [UInt8], decode: (UnsafeRawBufferPointer) -> T) throws -> T {
        try withUnsafeTemporaryAllocation(byteCount: 80, alignment: 8) { output in
            output.initializeMemory(as: UInt8.self, repeating: 0)
            var size = output.count
            let status = bytes.withUnsafeBytes { input in
                IOConnectCallStructMethod(connection, 2, input.baseAddress, input.count, output.baseAddress, &size)
            }
            guard status == 0, size == 80, output[40] == 0 else { throw Failure.sensors }
            return decode(UnsafeRawBufferPointer(output))
        }
    }

    private(set) var temperatures: (cpu: Float, gpu: Float)?
    private func sample() throws -> Float {
        temperatures = nil
        var cpu: Float = 0
        var graphics: Float?
        try memory.check()
        var readings = ThermalSample()
        for (index, request) in requests.enumerated() {
            let value = try? read(request) { $0.loadUnaligned(fromByteOffset: 48, as: Float.self) }
            if index == gpuIndex, let value {
                if value >= gpuLimit { throw Failure.temperature }
                gpu.record(value)
                graphics = value
            } else if let value {
                cpu = max(cpu, value)
            }
            readings.record(value)
        }
        let hottest = try readings.hottest(adaptive: memory.adaptiveSession)
        if !memory.adaptiveSession, cpu > 0, let graphics { temperatures = (cpu, graphics) }
        return hottest
    }

    struct ThermalSample {
        private var peak: Float = 0
        private var incomplete = false

        mutating func record(_ value: Float?) {
            guard let value, value > 0, value < 125 else {
                incomplete = true
                return
            }
            peak = max(peak, value)
        }

        func hottest(adaptive: Bool) throws -> Float {
            guard peak > 0, adaptive || !incomplete else { throw Failure.sensors }
            return peak
        }
    }

    // A warm reading resets the streak. During preflight and generation,
    // memory, telemetry and hard temperature failures stop immediately.
    static func awaitCool(read: () throws -> Float, wait: () -> Void,
                          swap: () -> UInt64? = { nil }) throws {
        var consecutive = 0
        var last: UInt64?
        for i in 0...60 {
            if i != 0 { wait() }
            let temperature = try read()
            guard temperature < 80 else { throw Failure.temperature }
            let current = swap()
            if current != last { consecutive = 0 }
            last = current
            consecutive = temperature < 55 ? consecutive + 1 : 0
            if consecutive == 5 { return }
        }
        throw Failure.cooldown
    }

    // Only idle readings can prime a follow-up. At 200 ms polling cadence
    // require a continuous four-second window and a fresh sample at submit.
    struct IdleWindow {
        private var first: ContinuousClock.Instant?
        private var last: ContinuousClock.Instant?
        private var swap: UInt64?
        var primed: Bool { first != nil }

        mutating func record(_ temperature: Float, used: UInt64?,
                             now: ContinuousClock.Instant = .now) throws -> Bool {
            guard temperature < 80 else { throw Failure.temperature }
            if temperature >= 55 || used == nil {
                self = IdleWindow()
                return false
            }
            if let last, now - last > .milliseconds(500) || now < last || swap != used {
                first = nil
            }
            last = now
            swap = used
            guard let first else { first = now; return false }
            return now - first >= .seconds(4)
        }
    }

    private var idle = IdleWindow()
    @discardableResult
    func idleSample() throws -> Bool {
        do {
            let temperature = try sample()
            return try idle.record(temperature, used: memory.cooldownBaseline)
        } catch Failure.sensors where memory.adaptiveSession {
            // sample() already checked thermalState, pressure and available RAM.
            idle = IdleWindow()
            return true
        }
    }

    func start() throws {
        pacing = Pacing()
        var window = idle
        idle = IdleWindow()
        if window.primed {
            let temperature = try sample()
            if try window.record(temperature, used: memory.previous) { return }
        }
        try Self.awaitCool(read: sample, wait: { Thread.sleep(forTimeInterval: 1) }, swap: { memory.previous })
    }

    // Back off only between submissions. No power, GPU or fan settings change.
    final class Pacing {
        private var nextSample: UInt64 = 0
        private var previous: Float?
        private var holdsNanos: UInt64 = 0
        private(set) var peak: Float = 0
        private(set) var pauseNanos: UInt64 = 0
        private(set) var pauses = 0
        private(set) var holds = 0

        func step(read: () throws -> Float, now: () -> UInt64, sleep: (UInt64) -> Void) throws {
            guard now() >= nextSample else { return }
            func measure() throws -> Float {
                let t = try read()
                guard t > 0, t < 125 else { throw Failure.sensors }
                peak = max(peak, t)
                guard t < 80 else { throw Failure.temperature }
                return t
            }
            func pause(_ ms: UInt64) -> UInt64 {
                let start = now()
                sleep(ms)
                let elapsed = now() - start
                pauseNanos += elapsed
                pauses += 1
                return elapsed
            }
            var t = try measure()
            let delay: UInt64 = t >= 65 ? 10 : (t >= 60 ? 4 : 0)
            var rising = t >= 65 && t - (previous ?? t) >= 5
            if delay > 0 && t < 70 && !rising {
                _ = pause(delay)
                let after = try measure()
                rising = after >= 65 && after - t >= 5
                t = after
            }
            if t >= 70 || rising {
                holds += 1
                var cool = 0
                while cool < 2 {
                    holdsNanos += pause(25)
                    t = try measure()
                    guard holdsNanos < 10_000_000_000 else { throw Failure.thermalTimeout }
                    cool = t < 64 ? cool + 1 : 0
                }
            }
            previous = t
            nextSample = now() + (t >= 65 ? 10_000_000 : (t >= 60 ? 20_000_000 : 25_000_000))
        }
    }

    func step() throws {
        try pacing.step(read: sample, now: { DispatchTime.now().uptimeNanoseconds },
                        sleep: { Thread.sleep(forTimeInterval: Double($0) / 1000) })
    }
}

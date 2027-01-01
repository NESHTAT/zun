import Foundation

// Only for owned GGUF/MLX sessions whose weights are already resident.
// The launch budget and the continuous InferenceGuard checks are separate.
enum TurnAdmission {
    static func check(available: Int64?, physical: Int64) throws {
        guard let available, physical > 0, (0...physical).contains(available) else {
            throw InferenceGuard.Failure.memory
        }
        // Keep 1/32 of unified memory free for macOS, bounded on small and large Macs.
        let reserve = min(gib, max(gib / 2, physical / 32))
        guard available >= reserve else {
            let missing = (reserve - available + (1 << 20) - 1) >> 20
            throw ModelCLI.Failure(error: text(
                "Free another \(missing) MiB and retry. The model is still loaded.",
                "Освободите ещё \(missing) МиБ и повторите вопрос. Модель остаётся в памяти."))
        }
    }
}

// Retry only transport failures of the authenticated /models probe.
// Never retry a generation request, a mismatched model or a safety failure.
struct GGUFHealth {
    private var misses = 0

    mutating func recovered() { misses = 0 }

    mutating func shouldRetry(_ error: Error) -> Bool {
        guard let failure = error as? URLError,
              [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(failure.code)
        else { return false }
        misses += 1
        return misses < 3
    }
}

// Confined to ServerGuard after construction. A warning blocks loading new
// weights, but does not evict a resident model that still has headroom.
final class AdaptiveMemory {
    var resident = false

    func check(pressure: Int32, available: Int64? = estimatedFreeRAM(),
               thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) throws {
        guard thermal == .nominal || thermal == .fair else { throw InferenceGuard.Failure.thermalState }
        guard pressure == 1 || (resident && pressure == 2) else { throw InferenceGuard.Failure.pressure }
        guard let available, (0...Int64(ProcessInfo.processInfo.physicalMemory)).contains(available)
        else { throw InferenceGuard.Failure.memory }
        guard available >= gib else { throw InferenceGuard.Failure.reserve }
    }

    func gate() -> InferenceGuard.MemoryGate {
        .init(adaptive: { try self.check(pressure: $0) })
    }
}

actor ServerGuard {
    struct TurnCPU {
        private(set) var peak: Float?

        mutating func beginTurn() { peak = nil }

        mutating func record(_ value: Float?) {
            guard let value, value > 0, value < 125 else { return }
            peak = max(peak ?? value, value)
        }
    }

    private var turnCPU = TurnCPU()
    private let guardrail: InferenceGuard
    private let policy: AdaptiveMemory?
    private nonisolated let fermion: Bool

    init(stable: Bool, daily: Bool = false, adaptive: Bool = false, fermion: Bool = false) throws {
        self.fermion = fermion
        let policy = adaptive && !daily ? AdaptiveMemory() : nil
        self.policy = policy
        let memory = policy?.gate() ?? .init(stableSwap: stable)
        guardrail = try InferenceGuard(memory: memory, gpuLimit: daily ? 68 : (fermion ? 70 : 80))
        if daily, (memory.previous ?? .max) > 262144 { throw InferenceGuard.Failure.swapLimit }
    }

    func markResident() { policy?.resident = true }

    // Race outside the actor: a blocked sensor call can also prevent entry to it.
    // A task group would wait for that call even after cancelling its child.
    nonisolated static func boundedRead<T: Sendable>(
        timeout: Duration = .seconds(2), coldDeadline: ContinuousClock.Instant? = nil,
        read: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let sensorDeadline = ContinuousClock.now + timeout
        let deadline = min(sensorDeadline, coldDeadline ?? sensorDeadline)
        let failure: InferenceGuard.Failure = deadline == sensorDeadline ? .sensors : .cooldown
        guard ContinuousClock.now < deadline else { throw failure }
        let (values, result) = AsyncThrowingStream<T, Error>.makeStream()
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            result.finish(throwing: failure)
        }
        let reader = Task {
            do { result.yield(try await read()); result.finish() }
            catch { result.finish(throwing: error) }
        }
        defer { timer.cancel(); reader.cancel(); result.finish() }
        var iterator = values.makeAsyncIterator()
        let value = try await iterator.next()
        try Task.checkCancellation()
        guard let value, ContinuousClock.now < deadline else { throw failure }
        return value
    }

    private func readSample() throws -> Bool {
        try Task.checkCancellation()
        let cold = try guardrail.idleSample()
        if fermion { turnCPU.record(guardrail.temperatures?.cpu) }
        return cold
    }

    nonisolated func sample() async throws -> Bool {
        guard fermion else { return try await readSample() }
        return try await Self.boundedRead { try await self.readSample() }
    }

    nonisolated func balancedSample() async throws -> [String: Float] {
        try await Self.boundedRead { try await self.readTemperatures() }
    }

    private func readTemperatures() throws -> [String: Float] {
        _ = try readSample()
        guard let pair = guardrail.temperatures else { throw InferenceGuard.Failure.sensors }
        return ["cpu": pair.cpu, "gpu": pair.gpu]
    }
    func beginTurn() {
        turnCPU.beginTurn()
        guardrail.beginTurn()
    }
    var turnReadings: (cpuPeak: Float?, gpu: InferenceGuard.GPUReadings) {
        (turnCPU.peak, guardrail.gpu)
    }
    var gpu: InferenceGuard.GPUReadings { guardrail.gpu }

    nonisolated func awaitCold() async throws {
        if fermion {
            return try await Self.awaitFermionCold { try await self.readSample() }
        }
        for _ in 0..<300 {
            try Task.checkCancellation()
            if try await sample() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw InferenceGuard.Failure.cooldown
    }

    nonisolated static func awaitFermionCold(
        until deadline: ContinuousClock.Instant = .now + .seconds(60),
        sample: @escaping @Sendable () async throws -> Bool
    ) async throws {
        // Sensor latency and time queued behind the watchdog count towards the same budget.
        while ContinuousClock.now < deadline {
            let cold = try await boundedRead(coldDeadline: deadline, read: sample)
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard now < deadline else { break }
            if cold { return }
            try await Task.sleep(until: min(deadline, now + .milliseconds(200)), clock: .continuous)
        }
        throw InferenceGuard.Failure.cooldown
    }
}

struct ServerPlan: Decodable {
    struct Estimate: Decodable {
        struct Scenario: Decodable {
            let context: Int
            let budget_gib: Double
            let margin_gib: Double?
        }
        let estimated_available_gib: Double?
        let scenarios: [Scenario]
    }
    let status, model: String
    let server: String?
    let memory_estimate: Estimate?
    let problems: [String]

    static func parse(_ data: Data, model: String, profile: String) throws -> ServerPlan {
        // The Inkling helper reports its endpoint only in the first line.
        let endpoint = "127.0.0.1:8003"
        let header = "ZUN \(profile) | \(model) | \(endpoint)\n".utf8
        guard data.starts(with: header) else { throw URLError(.cannotParseResponse) }
        let plan = try JSONDecoder().decode(Self.self, from: data.dropFirst(header.count))
        guard plan.model == model, (plan.server ?? endpoint) == endpoint else { throw URLError(.badServerResponse) }
        return plan
    }

    static func confirmed(_ data: Data, exit: Int32, target: MetalProfile) throws -> ServerPlan {
        guard let plan = try? parse(data, model: target.model, profile: target.profile),
              let estimate = plan.memory_estimate, let free = estimate.estimated_available_gib,
              free.isFinite, free > 0 else { throw MetalProfile.Failure.budget(target.context) }
        let rows = estimate.scenarios.filter { $0.context == target.context }
        guard rows.count == 1, let row = rows.first, row.budget_gib.isFinite, row.budget_gib > 0,
              let margin = row.margin_gib, margin.isFinite else { throw MetalProfile.Failure.budget(target.context) }
        guard margin > 0, free > row.budget_gib else {
            throw ModelCLI.Failure(error: plan.summary(context: target.context) +
                text(" Free some memory and check again.", " Закройте ненужные приложения и нажмите «Проверить память»."))
        }
        guard exit == 0, plan.status == "PREFLIGHT_OK", plan.problems.isEmpty else {
            throw MetalProfile.Failure.budget(target.context)
        }
        return plan
    }

    var summary: String {
        if let rows = memory_estimate?.scenarios, rows.count == 1 { return summary(context: rows[0].context) }
        return summary(context: 4096)
    }

    func summary(context: Int) -> String {
        guard let estimate = memory_estimate, let free = estimate.estimated_available_gib,
              let row = estimate.scenarios.first(where: { $0.context == context }) else {
            return text("Unable to estimate memory.", "Не удалось оценить память.")
        }
        let available = free.formatted(.number.precision(.fractionLength(2)))
        let required = row.budget_gib.formatted(.number.precision(.fractionLength(2)))
        var result = text("\(context / 1024)K: \(available) GiB available, \(required) GiB needed.",
                          "\(context / 1024)K: доступно \(available) ГиБ, нужно \(required) ГиБ.")
        if let margin = row.margin_gib, margin < 0 {
            let amount = (-margin).formatted(.number.precision(.fractionLength(2)))
            result += text(" Short by \(amount) GiB.", " Не хватает \(amount) ГиБ.")
        }
        return result
    }
}

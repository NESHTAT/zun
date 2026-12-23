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
    private let guardrail: InferenceGuard
    private let policy: AdaptiveMemory?

    init(stable: Bool, adaptive: Bool) throws {
        let policy = adaptive ? AdaptiveMemory() : nil
        self.policy = policy
        guardrail = try InferenceGuard(memory: policy?.gate() ?? .init(stableSwap: stable))
    }

    func markResident() { policy?.resident = true }

    func sample() throws -> Bool { try guardrail.idleSample() }

    func awaitCold() async throws {
        for _ in 0..<300 {
            try Task.checkCancellation()
            if try sample() { return }
            try await Task.sleep(for: .milliseconds(200))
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

    var summary: String {
        guard let estimate = memory_estimate, let free = estimate.estimated_available_gib,
              let row = estimate.scenarios.first(where: { $0.context == 4096 }) ??
                (estimate.scenarios.count == 1 ? estimate.scenarios.first : nil) else {
            return text("Unable to estimate memory.", "Не удалось оценить память.")
        }
        let available = free.formatted(.number.precision(.fractionLength(2)))
        let required = row.budget_gib.formatted(.number.precision(.fractionLength(2)))
        let window = row.context % 1024 == 0 ? "\(row.context / 1024)K" : String(row.context)
        var result = text("\(window): \(available) GiB available, \(required) GiB needed.",
                          "\(window): доступно \(available) ГиБ, нужно \(required) ГиБ.")
        if let margin = row.margin_gib, margin < 0 {
            let amount = (-margin).formatted(.number.precision(.fractionLength(2)))
            result += text(" Short by \(amount) GiB.", " Не хватает \(amount) ГиБ.")
        }
        return result
    }
}

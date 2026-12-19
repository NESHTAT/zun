import Foundation

// Keep one memory baseline across loading, idle time and every turn.
actor ServerGuard {
    private let guardrail: InferenceGuard

    init(stable: Bool) throws {
        guardrail = try InferenceGuard(memory: .init(stableSwap: stable))
    }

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
              let row = estimate.scenarios.first(where: { $0.context == 4096 }) else {
            return text("Unable to estimate memory.", "Не удалось оценить память.")
        }
        let available = free.formatted(.number.precision(.fractionLength(2)))
        let required = row.budget_gib.formatted(.number.precision(.fractionLength(2)))
        var result = text("4K: \(available) GiB available, \(required) GiB needed.",
                          "4K: доступно \(available) ГиБ, нужно \(required) ГиБ.")
        if let margin = row.margin_gib, margin < 0 {
            let amount = (-margin).formatted(.number.precision(.fractionLength(2)))
            result += text(" Short by \(amount) GiB.", " Не хватает \(amount) ГиБ.")
        }
        return result
    }
}

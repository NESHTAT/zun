import Foundation

struct Turn: Decodable {
    struct Timing: Decodable {
        let request, cooldown, library, engine_first_token, remaining_tokens: Double
    }

    let answer: String
    let prompt_tokens, generated_tokens: Int
    let host_waits: Int?
    let timing_ms: Timing

    enum ImportError: Error { case invalidReport }

    static func parse(_ data: Data) throws -> [Turn] {
        guard data.count <= 65536 else { throw ImportError.invalidReport }
        let lines = data.split(separator: 10)
        guard (1...4).contains(lines.count) else { throw ImportError.invalidReport }
        return try lines.map { line in
            let turn = try JSONDecoder().decode(Turn.self, from: Data(line))
            let t = turn.timing_ms
            guard (1...64).contains(turn.prompt_tokens), (1...64).contains(turn.generated_tokens),
                  (turn.host_waits ?? 0) >= 0,
                  [t.request, t.cooldown, t.library, t.engine_first_token, t.remaining_tokens]
                    .allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= t.request })
            else { throw ImportError.invalidReport }
            return turn
        }
    }

    static func load(_ url: URL) throws -> [Turn] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try parse(file.read(upToCount: 65537) ?? Data())
    }
}

// Mirrors the 4K planning scenario, not the live Metal allocation.
enum MiniPlan {
    static let gib = 1 << 30
    static let weights = 14_966_223_860
    static let kv = (40 * (1024 + 4096) + 8 * (4096 + 4096)) * 2 * (1024 + 16)
    static let history = 48 * 3 * (2 * 1024 + 2 * 2304) * 4
    static let reserve = 3 * gib
    static let total = weights + kv + history + reserve
}

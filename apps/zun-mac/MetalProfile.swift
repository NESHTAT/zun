import Foundation

struct MetalProfile: Decodable, Equatable {
    let model, profile: String
    let context: Int
    let reasoning_effort: String
    let max_tokens: Int
    let draft: String
    let prefix_cache: Bool

    static let names = ["Inkling-2-Mini-Uncensored-ZUN_q4", "Qwen4-35B-A3B-Uncensored-Mirai-M"]
    private struct Resource: Decodable {
        let version: Int
        let models: [String: MetalProfile]
    }

    static func decode(_ data: Data) throws -> [String: MetalProfile] {
        let file = try JSONDecoder().decode(Resource.self, from: data)
        guard file.version == 1, file.models.count == 2,
              let q = file.models["qwen4"], let i = file.models["inkling"],
              q.model == names[1], q.profile == "auto", q.context == 262144,
              q.reasoning_effort == "high", q.max_tokens == 8192, q.draft == "DFlash", q.prefix_cache,
              i.model == names[0], i.profile == "balanced", i.context == 32768,
              i.reasoning_effort == "low", i.max_tokens == 4096, i.draft == "off", !i.prefix_cache
        else { throw Failure.catalog }
        return [q.model: q, i.model: i]
    }

    private static let bundled: [String: MetalProfile] = {
        guard let url = Bundle.main.url(forResource: "model_profiles", withExtension: "json"),
              let profiles = try? decode(Data(contentsOf: url)) else { return [:] }
        return profiles
    }()

    static func lookup(_ name: String?) -> MetalProfile? { bundled[name ?? ""] }

    private static func qwen32(_ profile: String) -> MetalProfile {
        MetalProfile(model: names[1], profile: profile, context: 32768,
                     reasoning_effort: "low", max_tokens: 8192, draft: "DFlash", prefix_cache: false)
    }
    static let cool = qwen32("cool")
    static let balanced32 = qwen32("balanced")
    static let performance32 = qwen32("performance")
    var supervised: Bool { [Self.cool, Self.balanced32, Self.performance32].contains(self) }

    func arguments(dryRun: Bool) -> [String] {
        let start = model == Self.names[1] ? ["start", "qwen4", "--" + profile]
            : ["start", "inkling", "--" + profile, "--context-32k"]
        return start + (supervised ? ["--context-32k"] : []) + (dryRun ? ["--dry-run"] : [])
    }

    var summary: String {
        "Metal · \(profile) · \(context / 1024)K · Thinking \(reasoning_effort) · " +
        text("Output ≤ \(max_tokens)", "Ответ до \(max_tokens) токенов") +
        " · draft \(draft) · prefix cache \(prefix_cache ? "on" : "off")"
    }

    enum Failure: LocalizedError {
        case catalog, cli, budget(Int), status(Int), models
        var errorDescription: String? {
            switch self {
            case .catalog: return text("Invalid Metal profile.", "Нет совместимого профиля Metal.")
            case .cli: return text("Choose a trusted local zun CLI outside model folders.",
                                   "Выберите доверенный локальный CLI zun вне папки моделей.")
            case .budget(let n): return text("No confirmed memory headroom for \(n) tokens.",
                                             "Не удалось проверить память для \(n / 1024)K. Проверьте подключение движка и нажмите «Проверить память».")
            case .status(let n): return text("Engine did not confirm the requested \(n)-token profile.",
                                             "Движок не подтвердил профиль на \(n) токенов. Проверьте версию движка.")
            case .models: return text("Model ID mismatch.", "ID модели не подтверждён через /v1/models.")
            }
        }
    }

    func verify(_ live: RuntimeStatus, pid: Int32) throws {
        let owned = supervised
            ? live.supervisor_pid == Int(pid) && (live.pid ?? 0) > 0 && live.pid != Int(pid)
            : live.pid == Int(pid)
        guard pid > 0, owned, live.state == "ready",
              live.model == model, live.port == 8003, live.profile == profile,
              live.context == context, live.draft == draft, live.prefix_cache == prefix_cache
        else { throw Failure.status(context) }
    }

    func verifyModels(_ data: Data, code: Int?) throws {
        struct Models: Decodable {
            struct Item: Decodable { let id: String }
            let data: [Item]
        }
        guard code == 200, let result = try? JSONDecoder().decode(Models.self, from: data),
              result.data.map(\.id) == [model] else { throw Failure.models }
    }
}

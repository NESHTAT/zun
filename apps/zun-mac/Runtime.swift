import SwiftUI
import UniformTypeIdentifiers

struct RuntimeStatus: Decodable {
    struct Sensors: Decodable {
        let gpu_c: Double?
        let fans_rpm: [Double]?
        let swap_bytes: Int64?
    }
    var state: String
    var model: String?
    var port: Int?
    var profile: String?
    var returned_tokens: Int?
    var telemetry: Sensors?
}

struct Persona: Codable, Identifiable {
    let id: UUID
    let name, instruction: String
    let limit: Int
    let thinking: Bool
    let lora: Int?
}

struct ChatRecord: Codable, Identifiable {
    let id = UUID()
    let messages: [Message]
    // Older history and exports contain only messages. Never persist UI identities.
    private var name: String?
    private var pinned: Bool?
    enum CodingKeys: String, CodingKey { case messages, name, pinned }

    init(messages: [Message]) { self.messages = messages }

    static func cleanTitle(_ value: String) -> String {
        String(value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(90))
    }

    var title: String {
        let label = Self.cleanTitle(name ?? "")
        return label.isEmpty ? String((messages.first?.content ?? "").prefix(120)) : label
    }

    var isPinned: Bool { pinned == true }
    mutating func togglePin() { pinned = isPinned ? nil : true }
    mutating func rename(_ value: String) {
        let label = Self.cleanTitle(value)
        name = label.isEmpty ? nil : label
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query) ||
            messages.contains { $0.content.localizedCaseInsensitiveContains(query) }
    }
}

struct Message: Codable, Identifiable {
    let role: String
    let content: String
    var reasoning = ""
    let id = UUID()
    enum CodingKeys: String, CodingKey { case role, content }
}

struct Completion: Decodable {
    // Never echo raw server errors: they can include prompt fragments and local paths.
    static func failure(status: Int, data: Data) -> ModelCLI.Failure {
        struct Payload: Decodable {
            struct Detail: Decodable { let type: String?; let message: String? }
            let error: Detail
        }
        let detail = (try? JSONDecoder().decode(Payload.self, from: data))?.error
        let message = detail?.message?.lowercased() ?? ""
        if detail?.type == "exceed_context_size_error" || detail?.type == "context_length_exceeded" ||
            message.contains("exceeds the available context") || message.contains("exceeds the context size") {
            return ModelCLI.Failure(error: text(
                "The conversation exceeds the model context. Shorten your question or start a new chat.",
                "Диалог не помещается в контекст модели. Сократите вопрос или начните новый чат."))
        }
        return ModelCLI.Failure(error: text("The model rejected the request (HTTP \(status)).",
                                           "Модель отклонила запрос (HTTP \(status))."))
    }

    struct Timings: Decodable {
        let prompt_ms: Double?
        let predicted_n: Int?
        let predicted_per_second: Double?

        var decodeRate: Double? {
            guard let count = predicted_n, count > 1, let rate = predicted_per_second,
                  rate.isFinite, rate > 0 else { return nil }
            return rate
        }
    }
    struct Delta: Decodable { let content, reasoning_content: String? }
    struct Choice: Decodable {
        let delta: Delta?
        let finish_reason: String?
    }
    struct Usage: Decodable {
        struct Details: Decodable { let cached_tokens: Int? }
        let prompt_tokens: Int
        let completion_tokens: Int
        let prompt_tokens_details: Details?

        var valid: Bool {
            (0...Int(Int32.max)).contains(prompt_tokens) &&
            (0...Int(Int32.max)).contains(completion_tokens) &&
            (0...prompt_tokens).contains(prompt_tokens_details?.cached_tokens ?? 0)
        }
    }
    let choices: [Choice]
    let usage: Usage?
    let timings: Timings?

    // One instance per request. A finish chunk may still be followed by accounting.
    struct Stream {
        private let decoder = JSONDecoder()
        private var finishReason: String?
        private(set) var done = false
        private(set) var usage: Usage?
        private(set) var timings: Timings?
        private var remaining = 8 * 1024 * 1024

        mutating func consume(_ line: String) throws -> Delta? {
            guard !done else { throw URLError(.badServerResponse) }
            let size = line.utf8.count
            guard size <= 1024 * 1024, size < remaining else { throw URLError(.dataLengthExceedsMaximum) }
            remaining -= size + 1
            guard line.hasPrefix("data:") else { return nil }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { done = true; return nil }
            let data = Data(payload.utf8)
            guard let chunk = try? decoder.decode(Completion.self, from: data),
                  chunk.choices.count <= 1 else { throw URLError(.cannotDecodeContentData) }
            if let stats = chunk.usage, stats.valid { usage = stats }
            if let timing = chunk.timings { timings = timing }
            guard let choice = chunk.choices.first else { return nil }
            guard finishReason == nil else { throw URLError(.badServerResponse) }
            finishReason = choice.finish_reason
            return choice.delta
        }

        func validate(hasAnswer: Bool, hasReasoning: Bool, limit: Int) throws {
            guard done else {
                throw ModelCLI.Failure(error: text("The response stream ended early. Try again.",
                                                   "Связь с моделью прервалась. Повторите запрос."))
            }
            if finishReason == "length" {
                if !hasAnswer && hasReasoning {
                    throw ModelCLI.Failure(error: text(
                        "Reasoning used all \(limit) tokens. Raise the reply limit or reduce reasoning.",
                        "Все \(limit) токенов ушли на размышления. Увеличьте лимит ответа или снизьте уровень рассуждений."))
                }
                throw ModelCLI.Failure(error: text("Reply stopped at \(limit) tokens. Try a shorter answer.",
                                                   "Достигнут лимит ответа: \(limit) токенов. Попросите ответить короче."))
            }
            // Some local servers use [DONE] without a finish_reason.
            guard hasAnswer, finishReason == nil || finishReason == "stop" else {
                throw ModelCLI.Failure(error: text("The model did not finish its answer.",
                                                   "Модель не завершила ответ."))
            }
        }
    }
}

private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Totals: Codable {
    var requests = 0
    var prompt = 0
    var cached = 0
    var generated = 0
    var seconds = 0.0
}

// Optional, separately installed ZUN 0.1 runtime. The inspector remains independent.
@MainActor
final class Runtime: ObservableObject {
    static let models = ["Inkling-2-Mini-Uncensored-ZUN_q4", "Qwen4-35B-A3B-Uncensored-Mirai-M"]
    static let profiles = ["eco", "quiet", "performance"]
    static let endpoint = "http://127.0.0.1:8003/v1"
    @Published var location = UserDefaults.standard.string(forKey: "RuntimePath") ?? ""
    @Published var profile = "eco"
    @Published var effort = "default"
    @Published var museEffort = "low"
    @Published var limit = 1024
    @Published var qwenThinking = false
    @Published var stableSwap = false
    @Published var localLimit = 32
    @Published var localThinking = false
    @Published var paired = false
    @Published var persona: Persona?
    @Published var personas = (try? JSONDecoder().decode([Persona].self,
        from: UserDefaults.standard.data(forKey: "ChatPersonas") ?? Data())) ?? [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(personas), forKey: "ChatPersonas") }
    }
    func apply(_ value: Persona?) {
        guard child == nil else { return }
        persona = value
        localLimit = value?.limit ?? 32
        localThinking = value?.thinking ?? false
    }
    var replyBudget: Int { localThinking ? 64 : localLimit }
    @Published var status = RuntimeStatus(state: "stopped")
    @Published var problem = ""
    @Published var events: [String] = []
    @Published var session = Totals()
    @Published var lifetime = (try? JSONDecoder().decode(Totals.self,
        from: UserDefaults.standard.data(forKey: "Totals") ?? Data())) ?? Totals()
    @Published var messages: [Message] = [] { didSet { saveHistory() } }
    let liveReply = LiveReply()
    @Published private(set) var interrupted = ""
    @Published var history: [ChatRecord] = [] { didSet { saveHistory() } }
    @Published private(set) var storesHistory = false
    @Published private(set) var historyWarning = ""
    private var loadedHistory = false
    private var archiving = false

    func storeHistory(_ enabled: Bool) {
        historyWarning = ""
        if enabled {
            do {
                let saved = loadedHistory ? [] : try ChatStorage.load()
                _ = try ChatStorage.encode(exportable + saved)
                history += saved
                loadedHistory = true
            } catch {
                historyWarning = text("Could not read chats. Original file unchanged.",
                                      "Не удалось прочитать чаты. Исходный файл не изменён.")
                return
            }
        }
        storesHistory = enabled
        UserDefaults.standard.set(enabled, forKey: "saveLocalChats")
        saveHistory()
    }

    var exportable: [ChatRecord] {
        messages.isEmpty ? history : [ChatRecord(messages: messages)] + history
    }

    private func saveHistory() {
        guard storesHistory, !archiving else { return }
        do {
            try ChatStorage.save(exportable)
            historyWarning = ""
        } catch {
            historyWarning = text("Not saved. Check disk space and the 8 MiB history limit.",
                                  "Не сохранено. Проверьте место на диске и лимит истории 8 МиБ.")
        }
    }

    func revise(_ message: Message, again: Bool, catalog: Catalog) {
        guard !asking, pendingQuestion == nil, draft.isEmpty, ready, local == nil,
              message.role == "user", let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        archiving = true
        history.insert(ChatRecord(messages: messages), at: 0)
        archiving = false
        messages = Array(messages.prefix(index))
        interrupted = ""
        turnMetrics = []
        draft = message.content
        if again { submitDraft(catalog) }
    }
    @Published private(set) var startedAt = Date()
    private var resetAfterStop = false
    @Published var draft = "" { didSet { lastActivity = .now } }
    @Published private(set) var pendingQuestion: String?
    @Published var asking = false { didSet { lastActivity = .now } }
    @Published private(set) var local: LocalChat?
    @Published private(set) var localNote = ""
    struct Metric: Identifiable {
        let label, value: String
        var id: String { label }
    }
    @Published private(set) var turnMetrics: [Metric] = []
    private var pending = ""
    @Published private(set) var child: Process?
    private var monitor: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var safety: ServerGuard?
    private var apiSession: (alias: String, key: String, muse: Bool, qwen: Bool)?
    private var miraiPipe: Pipe?
    @Published private(set) var activeMode: SmartSelect.Mode?
    @Published private var launchChoices: [String: GGUFModel.Options] = [:]
    @Published private var activeContext: (id: String, tokens: Int)?
    func options(for model: GGUFModel) -> GGUFModel.Options {
        var options = launchChoices[model.id] ?? .init()
        if !model.contexts.contains(options.context ?? 4096) || model.contexts.count == 1 {
            options.context = 4096
        }
        return options
    }

    func context(for model: GGUFModel, available: Int64? = nil) -> Int {
        if let activeContext, activeContext.id == model.id { return activeContext.tokens }
        return model.resolve(options(for: model), available: available)
    }

    func chooseContext(_ tokens: Int?, for model: GGUFModel) {
        guard child == nil, !asking, model.contexts.contains(tokens ?? 4096) else { return }
        launchChoices[model.id, default: .init()].context = tokens
        clearServerNote()
    }

    func chooseCache(_ cache: GGUFModel.Cache, for model: GGUFModel) {
        guard child == nil, !asking else { return }
        launchChoices[model.id, default: .init()].cache = cache
        clearServerNote()
    }
    @Published private(set) var servingClients = false
    var apiModel: String? { ready ? apiSession?.alias : nil }
    private var clipboardRevision: Int?

    func copySessionKey() {
        guard ready, servingClients, let key = apiSession?.key else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        guard board.setString(key, forType: .string) else { return }
        let revision = board.changeCount
        clipboardRevision = revision
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if self?.clipboardRevision == revision { self?.clearSessionKey() }
        }
    }

    func clearSessionKey() {
        if let clipboardRevision, NSPasteboard.general.changeCount == clipboardRevision {
            NSPasteboard.general.clearContents()
        }
        clipboardRevision = nil
    }

    func keepForClients() {
        guard apiModel != nil else { return }
        servingClients = true
        idleChild = nil
    }

    // The shell history and curl's arguments contain no session credential.
    var terminalExample: String? {
        guard let alias = apiModel, servingClients else { return nil }
        return """
        (printf 'ZUN API key: '; IFS= read -rs zun_key && printf '\\n' && \
        printf 'Authorization: Bearer %s\\n' "$zun_key" | \
        /usr/bin/curl -q --noproxy '*' -sS -H @- -H 'Content-Type: application/json' \
        '\(Self.endpoint)/chat/completions' \
        -d '{"model":"\(alias)","messages":[{"role":"user","content":"Hello!"}],"max_tokens":512}'); echo
        """
    }
    private var mlxSession: MLXChat?
    private var lastActivity = ContinuousClock.now
    private weak var idleChild: Process?
    func checkIdle(minutes: Int) {
        guard !servingClients, [5, 15, 30, 60].contains(minutes), let child, ready, apiSession != nil || mlxSession != nil,
              !asking, pendingQuestion == nil, !cooling, draft.isEmpty else {
            idleChild = nil
            return
        }
        if idleChild !== child {
            idleChild = child
            lastActivity = .now
        } else if lastActivity.duration(to: .now) >= .seconds(minutes * 60) {
            idleChild = nil
            stop()
        }
    }
    @Published private(set) var serverNote = ""
    @Published private(set) var cooling = false
    private var request: Task<Void, Never>?
    private var token = UUID()
    private let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()

    var ready: Bool { child?.isRunning == true && status.state == "ready" && (mlxSession != nil || status.port == 8003) }
    var stopTitle: String {
        local == nil && mlxSession == nil ? text("Stop server", "Остановить сервер") : text("Stop session", "Остановить сессию")
    }
    var label: String {
        switch status.state {
        case "checking": return text("Checking", "Проверка")
        case "cooling": return text("Waiting for <55 °C", "Ждём охлаждения до <55 °C")
        case "generating": return text("Preparing answer", "Подготовка ответа")
        case "waiting": return text("Waiting for follow-up", "Ожидает следующий вопрос")
        case "ready": return text("Running", "Запущен")
        case "loading": return text("Loading", "Загрузка")
        case "stopping": return text("Stopping", "Остановка")
        case "unknown": return text("No response", "Нет связи")
        default: return text("Stopped", "Остановлен")
        }
    }

    var helper: URL? {
        guard !location.isEmpty else { return nil }
        let dir = URL(fileURLWithPath: location).appendingPathComponent("Contents/Helpers")
        let path = dir.appendingPathComponent("zun")
        guard FileManager.default.isExecutableFile(atPath: path.path),
              FileManager.default.isExecutableFile(atPath: dir.appendingPathComponent("zun-metal").path)
        else { return nil }
        return path
    }

    func chooseRuntime() {
        guard child == nil else { return }
        let panel = NSOpenPanel()
        panel.message = text("Select your trusted ZUN 0.1 app. Its bundled helper will run locally.",
                             "Выберите доверенную сборку ZUN 0.1. Приложение будет запускать её локальный движок.")
        panel.allowedContentTypes = [.applicationBundle]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let previous = location
        location = url.path
        guard helper != nil else {
            location = previous
            problem = text("Missing ZUN runtime helpers.", "В приложении нет движка ZUN.")
            return
        }
        UserDefaults.standard.set(location, forKey: "RuntimePath")
        problem = ""
    }

    func canStart(_ catalog: Catalog) -> Bool {
        guard child == nil, !asking, !catalog.busy, catalog.root != nil, catalog.progress == nil else { return false }
        if catalog.gguf != nil { return true }
        if catalog.mirai { return true }
        if catalog.mlx { return MLXChat.executable != nil && catalog.inspection?.weights.shards != nil }
        return helper != nil && catalog.inspection != nil && Self.models.contains(catalog.selection ?? "")
    }

    private func log(_ value: String) {
        events.insert(Date.now.formatted(date: .omitted, time: .standard) + "  " + value, at: 0)
        events = Array(events.prefix(80))
    }

    private nonisolated static func process(_ executable: URL, _ args: [String]) -> Process {
        let p = Process()
        p.executableURL = executable
        p.arguments = args
        p.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                         "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                         "TMPDIR": NSTemporaryDirectory()]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }

    private nonisolated static func readStatus(_ url: URL) async throws -> RuntimeStatus {
        try await Task.detached(priority: .utility) {
            let p = process(url, ["status"])
            let pipe = Pipe()
            p.standardOutput = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw URLError(.cannotConnectToHost) }
            return try JSONDecoder().decode(RuntimeStatus.self, from: data)
        }.value
    }

    func clearServerNote() {
        serverNote = ""
        if child == nil { problem = "" }
    }

    private nonisolated static func preflight(_ url: URL, root: URL, model: String, profile: String) async throws -> ServerPlan {
        try await Task.detached(priority: .utility) {
            let p = process(url, ["start", model, "--" + profile, "--dry-run"])
            p.environment?["ZUN_MODELS"] = root.path
            let pipe = Pipe()
            p.standardOutput = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let plan = try ServerPlan.parse(data, model: model, profile: profile)
            guard p.terminationStatus == 0 || plan.status == "BLOCKED" else { throw URLError(.badServerResponse) }
            return plan
        }.value
    }

    private func protectionMessage(_ error: Error) -> String {
        guard let failure = error as? InferenceGuard.Failure else { return error.localizedDescription }
        switch failure {
        case .sensors: return text("Temperature sensors unavailable.", "Нет данных датчиков температуры.")
        case .temperature, .thermalTimeout: return text("Stopped at 80 °C.", "Защита остановила запуск или работу при 80 °C.")
        case .cooldown: return text("Wait for the Mac to cool below 55 °C.", "Дождитесь охлаждения Mac ниже 55 °C.")
        case .memory: return text("Could not read available memory.", "Не удалось оценить доступную память.")
        case .reserve: return text("Less than 1 GiB available. Close other apps and retry.",
                                   "Доступно меньше 1 ГиБ. Закройте лишние приложения и повторите попытку.")
        case .thermalState: return text("macOS reports overheating. Let your Mac cool down.",
                                        "macOS сообщает о перегреве. Дайте Mac остыть.")
        case .pressure: return text("Memory pressure is high or unavailable. Free memory and retry.",
                                    "Памяти не хватает или её нагрузку не удалось проверить. Освободите память и повторите попытку.")
        default: return memoryProblem(String(describing: failure))
        }
    }

    private func liveStatus(_ url: URL, model: String) async throws -> RuntimeStatus {
        guard let session = apiSession else { return try await Self.readStatus(url) }
        if status.state == "loading" && miraiPipe == nil {
            let health = URLRequest(url: URL(string: "http://127.0.0.1:8003/health")!, timeoutInterval: 3)
            let (_, response) = try await http.data(for: health)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.cannotConnectToHost) }
        }
        var req = URLRequest(url: URL(string: Self.endpoint + "/models")!, timeoutInterval: 3)
        req.setValue("Bearer " + session.key, forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: req)
        struct Models: Decodable {
            struct Item: Decodable { let id: String; let context_length: Int? }
            let data: [Item]
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              try JSONDecoder().decode(Models.self, from: data).data.contains(where: {
                  $0.id == session.alias && (miraiPipe == nil || $0.context_length == 131072)
              })
        else { throw URLError(.badServerResponse) }
        return RuntimeStatus(state: "ready", model: model, port: 8003, profile: miraiPipe == nil ? "GGUF" : "Metal")
    }

    func start(_ catalog: Catalog, checkOnly: Bool = false, sendDraft: Bool = false) {
        let submittedAt = sendDraft ? ContinuousClock.now : nil
        let gguf = catalog.gguf
        let mirai = catalog.mirai
        let options = gguf.map { self.options(for: $0) } ?? .init()
        let mlx = catalog.mlx ? MLXChat() : nil
        guard canStart(catalog), let model = catalog.selection, let root = catalog.root,
              let url = mirai ? Mirai.worker : (mlx != nil ? MLXChat.executable : (gguf == nil ? helper : StarterRuntime.location)),
              Self.profiles.contains(profile) else { return }
        if sendDraft {
            guard !checkOnly, catalog.serverMode,
                  !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            pendingQuestion = draft
        }
        let mode = profile
        let selectionID = catalog.selectionID
        let stable = stableSwap
        let alias = mirai ? model : "zun-" + UUID().uuidString
        let folder = root.appendingPathComponent(model)
        let p = Self.process(url, gguf == nil ? ["start", model, "--" + mode] : [])
        if mirai {
            apiSession = (model, UUID().uuidString.lowercased(), false, false)
            p.environment?["HF_HUB_OFFLINE"] = "1"
            p.environment?["MIRAI_FILE_LOG"] = "0"
        } else if let mlx {
            mlxSession = mlx
            mlx.configure(p, folder: root.appendingPathComponent(model))
        } else if let gguf {
            apiSession = (alias, UUID().uuidString, gguf.museGlimmer, gguf.smartQwen)
            p.qualityOfService = .utility
        } else { p.environment?["ZUN_MODELS"] = root.path }
        let errors = Pipe()
        p.standardError = errors
        problem = ""
        serverNote = ""
        child = p
        status = RuntimeStatus(state: "checking", model: model, profile: mode)
        log(label + " · " + mode)
        monitor = Task { [self] in
            guard child === p, !Task.isCancelled else { return }
            do {
                let plan: ServerPlan
                if mirai { plan = try Mirai.plan(folder) }
                else if mlx != nil { plan = try await MLXChat.plan(root: root, name: model) }
                else if let gguf { plan = try gguf.preflight(options).plan }
                else { plan = try await Self.preflight(url, root: root, model: model, profile: mode) }
                guard child === p, !Task.isCancelled else { return }
                serverNote = plan.summary
                if checkOnly, let mlx, plan.problems.isEmpty {
                    // This child exits before importing MLX or opening weights.
                    // A full model budget is still mandatory on every launch.
                    do {
                        try AdaptiveMemory().gate().check()
                        let detail = try await mlx.check(p)
                        guard child === p, !Task.isCancelled else { return }
                        serverNote = detail + " " + plan.summary
                    } catch {
                        guard child === p else { return }
                        if !Task.isCancelled { problem = protectionMessage(error) }
                    }
                    reset()
                    return
                }
                guard plan.status == "PREFLIGHT_OK", plan.problems.isEmpty else {
                    problem = text("Launch blocked. ", "Запуск заблокирован. ") + plan.summary
                    if let cause = plan.problems.first, !cause.contains("estimated memory") {
                        problem += " " + String(cause.prefix(160))
                    }
                    serverNote = ""
                    reset()
                    return
                }
                if checkOnly {
                    if gguf != nil || mirai { try AdaptiveMemory().gate().check() }
                    reset()
                    return
                }
                if gguf != nil {
                    let executable = try await StarterRuntime.prepare()
                    guard child === p, !Task.isCancelled else { return }
                    p.executableURL = executable
                }
                if !mirai, gguf == nil, let helper {
                    let existing = try await Self.readStatus(helper)
                    guard self.child === p, !Task.isCancelled else { return }
                    guard existing.state == "stopped" else {
                        problem = text("Another ZUN server is active.", "Уже запущен другой сервер ZUN.")
                        reset()
                        return
                    }
                }
                let guardrail = try ServerGuard(stable: stable, adaptive: mirai || gguf != nil || mlx != nil)
                status.state = "cooling"
                try await guardrail.awaitCold()
                guard child === p, !Task.isCancelled else { return }
                // Inspecting MLX can take long enough to invalidate the cold window.
                // Finish all asynchronous work before sampling free RAM and ports.
                var inspected: Inspection?
                if mlx != nil {
                    inspected = try await MLXChat.inspect(root: root, name: model)
                    try await guardrail.awaitCold()
                }
                guard child === p, !Task.isCancelled else { return }
                guard catalog.selectionID == selectionID, catalog.root == root, !catalog.busy,
                      catalog.progress == nil else { reset(); return }
                var context = 4096
                if mirai || gguf != nil || mlx != nil {
                    let current: ServerPlan
                    if mirai {
                        current = try Mirai.plan(folder)
                        context = 131072
                    } else if let gguf {
                        (context, current) = try gguf.preflight(options)
                        serverNote = current.summary
                    } else if let inspected {
                        current = try MLXChat.plan(inspection: inspected, name: model, free: estimatedFreeRAM())
                    } else { reset(); return }
                    guard current.status == "PREFLIGHT_OK" else { problem = current.summary; reset(); return }
                    guard GGUFModel.portAvailable(8003), GGUFModel.portAvailable(8001) else {
                        problem = text("Local port 8001 or 8003 in use. Stop the other server first.",
                                       "Порт 8001 или 8003 занят. Сначала остановите другой сервер.")
                        reset()
                        return
                    }
                }
                // Power source and thermal state may change during the cold-start wait.
                if mirai, let session = apiSession {
                    let requested = SmartSelect.Mode(rawValue: UserDefaults.standard.string(forKey: "studioMode") ?? "") ?? .auto
                    p.arguments = Mirai.arguments(folder: folder, mode: requested)
                    activeMode = requested
                    activeContext = (model, context)
                    let input = Pipe()
                    try input.fileHandleForWriting.write(contentsOf: Data((session.key + "\n").utf8))
                    miraiPipe = input
                    p.standardInput = input.fileHandleForReading
                } else if let gguf {
                    guard let session = apiSession, session.alias == alias else { throw CancellationError() }
                    let requested = SmartSelect.Mode(rawValue: UserDefaults.standard.string(forKey: "studioMode") ?? "") ?? .auto
                    let resolved = requested.resolved
                    p.arguments = gguf.arguments(alias: alias, mode: resolved, context: context, cache: options.cache)
                    activeContext = (gguf.id, context)
                    activeMode = resolved
                    // Send just one line before exec. No credential in argv, env or a disk file.
                    let input = Pipe()
                    try input.fileHandleForWriting.write(contentsOf: Data((session.key + "\n").utf8))
                    try input.fileHandleForWriting.close()
                    p.standardInput = input.fileHandleForReading
                }
                let runAt = ContinuousClock.now
                try p.run()
                status.state = "loading"
                safety = guardrail
                watchdog = Task.detached(priority: .userInitiated) { [weak self] in
                    do {
                        while !Task.isCancelled && p.isRunning {
                            _ = try await guardrail.sample()
                            try await Task.sleep(for: .milliseconds(100))
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        await self?.protectionStopped(p, error: error)
                    }
                }
                let diagnostic = Task.detached(priority: .utility) {
                    var tail = Data()
                    while true {
                        let chunk = errors.fileHandleForReading.availableData
                        if chunk.isEmpty { break }
                        tail.append(chunk)
                        tail = tail.suffix(8192)
                    }
                    p.waitUntilExit()
                    return String(decoding: tail, as: UTF8.self)
                }
                Task { @MainActor [weak self] in
                    let detail = await diagnostic.value
                    guard let self, self.child === p else { return }
                    if p.terminationStatus != 0 && self.status.state != "stopping" {
                        self.problem = Self.serverProblem(detail, code: p.terminationStatus)
                        if gguf != nil {
                            self.problem += text(" Check GGUF compatibility and memory.",
                                                 " Проверьте совместимость GGUF и доступную память.")
                        } else if mlx != nil {
                            self.problem = text("MLX stopped. Check model, tokenizer and runtime compatibility.",
                                                "MLX остановлен. Проверьте совместимость модели, токенизатора и движка.")
                        }
                    }
                    self.reset()
                }
                session = Totals()
                var firstReady = true
                @MainActor func didBecomeReady() {
                    guard firstReady, self.child === p, self.ready else { return }
                    let readyAt = ContinuousClock.now
                    firstReady = false
                    guard catalog.selectionID == selectionID, catalog.root == root else {
                        self.stop()
                        return
                    }
                    let saved = self.draft
                    let question = self.pendingQuestion
                    self.clearChat()
                    self.draft = saved
                    if let question, question == saved, let submittedAt {
                        self.send(coldStart: ColdStart(submittedAt: submittedAt, runAt: runAt, readyAt: readyAt))
                    }
                }
                if let mlx {
                    let timeout = Task { [weak self] in
                        try await Task.sleep(for: .seconds(120))
                        guard let self, self.child === p, self.status.state == "loading" else { return }
                        self.problem = text("MLX load timeout.", "Превышено время загрузки MLX.")
                        self.stop()
                    }
                    defer { timeout.cancel() }
                    try await mlx.waitReady()
                    await guardrail.markResident()
                    guard child === p, !Task.isCancelled, p.isRunning else { return }
                    status = RuntimeStatus(state: "ready", model: model, profile: "MLX")
                    log(label)
                    didBecomeReady()
                    return
                }
                let deadline = ContinuousClock.now + .seconds(120)
                var health = GGUFHealth()
                while !Task.isCancelled && p.isRunning {
                    try await Task.sleep(for: .seconds(ready ? 4 : 1))
                    let next: RuntimeStatus
                    do {
                        next = try await liveStatus(url, model: model)
                    } catch {
                        guard self.child === p, !Task.isCancelled, status.state != "stopping" else { return }
                        if mirai || gguf != nil {
                            if status.state == "loading" {
                                if ContinuousClock.now < deadline { continue }
                            } else if health.shouldRetry(error) {
                                status.state = "unknown"
                                continue
                            }
                            problem = text("Model server unavailable.", "Сервер модели не отвечает.")
                            stop()
                            return
                        }
                        if status.state != "loading" { status.state = "unknown" }
                        continue
                    }
                    if firstReady, mirai || gguf != nil, next.state == "ready", next.model == model, next.port == 8003 {
                        await guardrail.markResident()
                    }
                    guard self.child === p, !Task.isCancelled, status.state != "stopping" else { return }
                    if next.model == model, next.port == 8003 {
                        health.recovered()
                        let changed = status.state != next.state
                        status = next
                        if changed { log(label) }
                        didBecomeReady()
                    } else if gguf != nil {
                        problem = text("GGUF server unavailable.", "Сервер GGUF не отвечает.")
                        stop()
                        return
                    } else if status.state != "loading" {
                        status.state = "unknown"
                    }
                }
            } catch {
                guard self.child === p, !Task.isCancelled else { return }
                problem = protectionMessage(error)
                if p.isRunning { stop() } else { reset() }
            }
        }
    }

    private func protectionStopped(_ process: Process, error: Error) {
        guard child === process else { return }
        problem = protectionMessage(error)
        stop()
    }

    static func serverProblem(_ detail: String, code: Int32) -> String {
        let causes = [
            ("wait for Tg0a below 60 C", "Wait for GPU below 60 °C.", "Дождитесь охлаждения GPU ниже 60 °C."),
            ("Tg0a reached 70 C", "GPU reached 70 °C.", "GPU нагрелся до 70 °C."),
            ("swap grew by 64 MiB", "Swap grew by 64 MiB.", "Swap вырос на 64 МиБ."),
            ("memory pressure elevated", "Check memory pressure.", "Проверьте нагрузку на память."),
            ("Tg0a unavailable", "GPU sensor unavailable.", "Датчик температуры GPU недоступен."),
            ("Address already in use", "Server port in use.", "Порт сервера уже занят.")
        ]
        let prefix = text("Server stopped. ", "Сервер остановлен. ")
        for (marker, en, ru) in causes where detail.contains(marker) { return prefix + text(en, ru) }
        return prefix + text("Exit code: \(code).", "Код завершения: \(code).")
    }

    private func reset() {
        pendingQuestion = nil
        mlxSession = nil
        clearSessionKey()
        apiSession = nil
        try? miraiPipe?.fileHandleForWriting.close()
        miraiPipe = nil
        activeMode = nil
        activeContext = nil
        servingClients = false
        watchdog?.cancel()
        watchdog = nil
        safety = nil
        cooling = false
        monitor?.cancel()
        monitor = nil
        child = nil
        status = RuntimeStatus(state: "stopped")
        log(problem.isEmpty ? label : problem)
        if asking { cancelAnswer() }
    }

    func stop() {
        guard let p = child else { return }
        pendingQuestion = nil
        if let local {
            liveReply.stop()
            local.stop()
            status.state = "stopping"
            return
        }
        status.state = "stopping"
        monitor?.cancel()
        watchdog?.cancel()
        if asking { cancelAnswer() }
        // Only signal the process started here, never a server owned by another app.
        if p.isRunning {
            p.terminate()
            if apiSession != nil || mlxSession != nil {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard self?.child === p, p.isRunning else { return }
                    kill(p.processIdentifier, SIGKILL)
                }
            }
        } else { reset() }
    }

    private func clearChat() {
        guard local == nil else { return }
        pendingQuestion = nil
        cooling = false
        liveReply.reset()
        interrupted = ""
        if !messages.isEmpty {
            archiving = true
            history.insert(ChatRecord(messages: messages), at: 0)
            archiving = false
        }
        localNote = ""
        turnMetrics = []
        token = UUID()
        request?.cancel()
        request = nil
        messages = []
        asking = false
        draft = ""
    }

    func newChat() {
        problem = ""
        if local != nil {
            resetAfterStop = true
            stop()
        } else {
            // MLX streams all turns through one pipe without request IDs.
            // Never let an unfinished turn feed packets into a new conversation.
            if pendingQuestion != nil || (mlxSession != nil && asking) { stop() }
            clearChat()
        }
    }

    func cancelAnswer() {
        if local != nil { stop(); return }
        if mlxSession != nil && status.state != "stopping" && child != nil { stop(); return }
        cooling = false
        interrupted = liveReply.interruptedText
        liveReply.stop()
        token = UUID()
        request?.cancel()
        request = nil
        asking = false
    }

    func clearTotals() {
        lifetime = Totals()
        UserDefaults.standard.removeObject(forKey: "Totals")
    }

    func canChatLocally(_ catalog: Catalog) -> Bool {
        if local != nil { return status.state == "waiting" }
        return child == nil && messages.isEmpty && catalog.localModel != nil && catalog.progress == nil &&
            catalog.root != nil && catalog.inspection != nil && !catalog.busy
    }

    func sendLocal(_ catalog: Catalog, check: Bool = false) {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canChatLocally(catalog), !asking, !prompt.isEmpty, !check || local == nil else { return }
        guard prompt.utf8.count < 4096, !prompt.contains(where: \.isNewline), prompt != "/exit" else {
            problem = text("Enter one short line.", "Введите одну короткую строку.")
            return
        }
        problem = ""
        localNote = ""
        turnMetrics = []
        let first = local == nil
        if first, let root = catalog.root, let model = catalog.localModel {
            let chat = LocalChat(root: root, model: model, checking: check,
                                 stableSwap: stableSwap, limit: replyBudget, thinking: localThinking,
                                 instruction: persona?.instruction ?? "", lora: persona?.lora, paired: paired)
            local = chat
            child = chat.process
            status = RuntimeStatus(state: "checking", model: model)
            if !check { session = Totals() }
        }
        guard let chat = local else { return }
        liveReply.reset()
        interrupted = ""
        startedAt = Date()
        asking = true
        pending = prompt
        status.state = check ? "checking" : "generating"
        do {
            try chat.submit(prompt)
        } catch {
            chat.stop()
            finishLocal(chat, error: error)
            return
        }
        guard first else { return }
        request = Task {
            do {
                try await chat.read { packet in
                    guard self.local === chat, self.status.state != "stopping" else { return }
                    if let thought = packet.reasoning_delta {
                        guard self.asking, chat.thinking, !chat.checking, packet.delta == nil,
                              self.liveReply.received.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                        self.liveReply.reasoning += thought
                        return
                    }
                    if let delta = packet.delta {
                        guard self.asking, !chat.checking else { throw CocoaError(.fileReadCorruptFile) }
                        self.liveReply.append(delta)
                        return
                    }
                    if !chat.checking {
                        guard packet.answer == self.liveReply.received,
                              (packet.reasoning_content ?? "") == self.liveReply.reasoning
                        else { throw CocoaError(.fileReadCorruptFile) }
                        await self.liveReply.finish()
                        guard self.local === chat, self.status.state != "stopping" else { return }
                    }
                    try self.received(packet, chat: chat)
                }
                finishLocal(chat, error: asking ? CocoaError(.fileReadUnknown) : nil)
            } catch {
                chat.stop()
                finishLocal(chat, error: error)
            }
        }
    }

    private func received(_ result: LocalChat.Packet, chat: LocalChat) throws {
        guard asking, let prompt = result.prompt_tokens else { throw CocoaError(.fileReadCorruptFile) }
        if chat.checking {
            guard result.checked == true, let count = result.tensors, result.visits == 48,
                  let memory = result.memory else { throw CocoaError(.fileReadCorruptFile) }
            localNote = text("Input: \(prompt) tokens · \(count) tensors · 48 visits",
                             "Вход: \(prompt) токенов · \(count) тензоров · 48 вызовов")
            if let positions = result.positions {
                localNote += text("\nKV cache: \(positions) positions", "\nКеш KV: \(positions) позиций")
            }
            if let scale = result.lora_percent { localNote += "\nLoRA · \(scale)%" }
            if let count = result.prefill_batches {
                localNote += text("\nInput batches: \(count)", "\nПакетов ввода: \(count)")
            }
            if memory != "ok" { problem = memoryProblem(memory) }
        } else {
            guard let answer = result.answer, let generated = result.generated_tokens,
                  let timing = result.timing_ms else { throw CocoaError(.fileReadCorruptFile) }
            messages += [Message(role: "user", content: pending),
                         Message(role: "assistant", content: answer, reasoning: liveReply.reasoning)]
            draft = ""
            record(prompt: prompt, generated: generated, cached: 0, seconds: timing.request / 1000)
            updateMetrics(timing: timing, waits: result.host_waits, scratch: result.visit_scratch,
                          thermal: result.thermal)
            if !chat.thinking && chat.submitted < LocalChat.turns { status.state = "waiting" }
            log(text("Local answer received", "Получен ответ встроенного ядра"))
        }
        asking = false
    }

    struct ColdStart {
        let submittedAt, runAt, readyAt: ContinuousClock.Instant

        func durations(firstTextAt: ContinuousClock.Instant?) -> (ready: Double, launch: Double, first: Double?) {
            (readyAt.seconds(since: submittedAt), readyAt.seconds(since: runAt),
             firstTextAt?.seconds(since: submittedAt))
        }
    }

    private func updateMetrics(timing: LocalChat.Packet.Timing? = nil, waits: Int? = nil,
                               server: Completion.Timings? = nil, usage: Completion.Usage? = nil,
                               coldStart: ColdStart? = nil,
                               scratch: LocalChat.Packet.Scratch? = nil, thermal: LocalChat.Packet.Thermal? = nil) {
        var rows: [Metric] = []
        func add(_ label: String, _ seconds: Double) {
            let value = seconds.formatted(.number.precision(.fractionLength(2))) + text(" s", " с")
            rows.append(Metric(label: label, value: value))
        }
        if let start = coldStart {
            let elapsed = start.durations(firstTextAt: liveReply.firstTextAt)
            add(text("Enter → ready", "Enter → готовность"), elapsed.ready)
            add(text("Process launch → ready", "Запуск процесса → готовность"), elapsed.launch)
            if let first = elapsed.first {
                add(text("Enter → first text", "Enter → первый текст"), first)
            }
        }
        if let first = liveReply.firstTextSeconds { add(text("First text in ZUN", "До текста в ZUN"), first) }
        if let usage {
            rows.append(Metric(label: text("Input / output", "Вход / выход"),
                               value: "\(usage.prompt_tokens) / \(usage.completion_tokens)"))
        }
        if let ms = server?.prompt_ms, ms.isFinite, ms >= 0 {
            add(text("Prompt processing", "Обработка ввода"), ms / 1000)
        }
        if let rate = server?.decodeRate {
            let value = rate.formatted(.number.precision(.fractionLength(1)))
            rows.append(Metric(label: text("Generation", "Генерация"), value: value + text(" tok/s", " ток/с")))
        }
        if let timing {
            add(text("First engine token", "Первый токен ядра"), timing.engine_first_token / 1000)
            add(text("Cooldown", "Охлаждение"), timing.cooldown / 1000)
            add(text("CLI request", "Запрос CLI"), timing.request / 1000)
        }
        if let thermal {
            let peak = thermal.peak_c.formatted(.number.precision(.fractionLength(1)))
            rows.append(Metric(label: text("Peak during inference", "Пик при генерации"), value: "\(peak) °C"))
            let duration = thermal.pause_ms.formatted(.number.precision(.fractionLength(1)))
            rows.append(Metric(label: text("Thermal pauses", "Термопаузы"),
                               value: "\(thermal.pauses) · \(duration)" + text(" ms", " мс")))
        }
        if let waits { rows.append(Metric(label: text("GPU waits", "Ожиданий GPU"), value: "\(waits)")) }
        if let scratch {
            rows.append(Metric(label: text("Scratch reuse", "Повтор буферов"),
                               value: "\(scratch.hits) / \(scratch.hits + scratch.allocations)"))
        }
        turnMetrics = rows
    }

    private func memoryProblem(_ reason: String) -> String {
        switch reason {
        case "swapLimit", "chat stopped: swap exceeds 512 MiB":
            return text("Swap exceeds 512 MiB.", "Занято более 512 МиБ swap. Освободите память.")
        case "swapSensor", "chat stopped: swap sensor unavailable":
            return text("Swap reading unavailable.", "Не удалось проверить swap.")
        case "swapGrowth", "chat stopped: swap increased":
            return text("Swap increased. Generation stopped.", "Swap вырос. Генерация остановлена.")
        case "swap", "chat stopped: swap is in use":
            return text("Zero swap required. See Profile → Stable swap.",
                        "Для запуска нужен нулевой swap. См. «Профиль» → «Swap без роста».")
        default: return text("Memory pressure check failed.", "Проверка давления памяти не пройдена.")
        }
    }

    private func finishLocal(_ chat: LocalChat, error: Error?) {
        guard local === chat else { return }
        if asking { interrupted = liveReply.interruptedText }
        liveReply.stop()
        if status.state != "stopping", let error {
            let detail = error.localizedDescription
            if detail.hasPrefix("chat stopped: swap") { problem = memoryProblem(detail) }
            else if detail.hasPrefix("chat stopped: memory pressure") { problem = memoryProblem("pressure") }
            else if detail.contains("thermal holds reached") {
                problem = text("Stopped after 10 seconds of thermal holds. Let your Mac cool down.",
                               "Паузы для охлаждения достигли 10 секунд. Дайте Mac остыть.")
            }
            else if detail.contains("temperature exceeded") {
                problem = text("Paused at 80 °C. Let your Mac cool down before retrying.",
                               "При 80 °C защита остановила ответ. Дайте Mac остыть и повторите запрос.")
            } else if detail.contains("consecutive readings") {
                problem = text("Your Mac is still warm. Retry once it cools below 55 °C.",
                               "Mac ещё не остыл. Повторите запрос при температуре ниже 55 °C.")
            } else if detail.contains("generation limit") {
                problem = text("Reply stopped at \(replyBudget) tokens. Try a shorter answer.",
                               "Достигнут лимит ответа: \(replyBudget) токенов. Попросите ответить короче.")
            } else if detail.contains("exceeds") && detail.contains("tokens") {
                problem = text("Please shorten your question.", "Сократите вопрос и попробуйте снова.")
            }
            else { problem = detail }
        }
        local = nil
        child = nil
        request = nil
        pending = ""
        asking = false
        status = RuntimeStatus(state: "stopped")
        if resetAfterStop {
            resetAfterStop = false
            clearChat()
        }
    }

    private func record(prompt: Int, generated: Int, cached: Int, seconds: Double) {
        for target in [\Runtime.session, \Runtime.lifetime] {
            self[keyPath: target].requests += 1
            self[keyPath: target].seconds += seconds
            self[keyPath: target].prompt += prompt
            self[keyPath: target].cached += cached
            self[keyPath: target].generated += generated
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(lifetime), forKey: "Totals")
    }

    func canSubmit(_ catalog: Catalog) -> Bool {
        guard !asking, pendingQuestion == nil else { return false }
        if ready { return true }
        if catalog.serverMode { return canStart(catalog) }
        if child != nil { return canChatLocally(catalog) }
        return catalog.localModel != nil && catalog.inspection != nil && catalog.root != nil &&
            catalog.progress == nil && !catalog.busy
    }

    // Both chat surfaces enter the same launch path. Keep the previous conversation
    // until the new server is ready; local sessions require an empty transcript.
    func submitDraft(_ catalog: Catalog) {
        guard canSubmit(catalog),
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if ready { send(); return }
        if catalog.serverMode { start(catalog, sendDraft: true); return }
        if child == nil && !messages.isEmpty {
            let saved = draft
            newChat()
            draft = saved
        }
        sendLocal(catalog)
    }

    private func send(coldStart: ColdStart? = nil) {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ready, !asking, !prompt.isEmpty, let model = status.model,
              let url = child?.executableURL, let safety else { return }
        let id = UUID()
        token = id
        let turns = messages + [Message(role: "user", content: prompt)]
        turnMetrics = []
        liveReply.reset()
        interrupted = ""
        startedAt = Date()
        asking = true
        problem = ""
        request = Task {
            guard token == id, !Task.isCancelled else { return }
            defer { if token == id { asking = false; cooling = false; request = nil } }
            do {
                cooling = true
                if mlxSession == nil {
                    let live = try await liveStatus(url, model: model)
                    guard token == id, ready, live.state == "ready", live.model == model, live.port == 8003
                    else { throw URLError(.cannotConnectToHost) }
                }
                try await safety.awaitCold()
                guard token == id, !Task.isCancelled else { return }
                guard ready else { throw URLError(.cannotConnectToHost) }
                if apiSession != nil || mlxSession != nil {
                    try TurnAdmission.check(available: estimatedFreeRAM(), physical: Int64(ProcessInfo.processInfo.physicalMemory))
                }
                cooling = false
                let start = ContinuousClock.now
                var usage: Completion.Usage?
                var serverTimings: Completion.Timings?
                if let mlxSession {
                    usage = try await mlxSession.send(turns, limit: limit) { value in
                        if id == self.token { self.liveReply.append(value) }
                    }
                } else {
                    var req = URLRequest(url: URL(string: Self.endpoint + "/chat/completions")!)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    struct Body: Encodable {
                        let model: String
                        let messages: [Message]
                        let reasoning_effort: String?
                        let chat_template_kwargs: [String: Bool]?
                        let temperature, top_p: Double?
                        let top_k: Int?
                        let max_tokens: Int
                        let stream_options: [String: Bool]?
                        let stream = true
                    }
                    if let session = apiSession {
                        req.setValue("Bearer " + session.key, forHTTPHeaderField: "Authorization")
                    }
                    let muse = apiSession?.muse == true
                    req.httpBody = try JSONEncoder().encode(Body(model: apiSession?.alias ?? model, messages: turns,
                                                                reasoning_effort: muse ? museEffort : (miraiPipe != nil ? (effort == "default" ? "low" : effort) : (apiSession == nil ? effort : nil)),
                                                                chat_template_kwargs: apiSession?.qwen == true ? ["enable_thinking": qwenThinking] : nil,
                                                                temperature: muse ? 1.0 : (miraiPipe != nil ? 0 : nil), top_p: muse ? 0.95 : nil,
                                                                top_k: muse ? 64 : nil,
                                                                max_tokens: limit,
                                                                stream_options: apiSession != nil ? ["include_usage": true] : nil))
                    let (bytes, response) = try await http.bytes(for: req)
                    guard id == token, let status = (response as? HTTPURLResponse)?.statusCode else {
                        throw URLError(.badServerResponse)
                    }
                    if status != 200 {
                        var data = Data()
                        for try await byte in bytes.prefix(8192) { data.append(byte) }
                        throw Completion.failure(status: status, data: data)
                    }
                    var stream = Completion.Stream()
                    for try await line in bytes.lines {
                        guard id == token, !Task.isCancelled else { return }
                        if let delta = try stream.consume(line) {
                            if let reasoning = delta.reasoning_content { liveReply.reasoning += reasoning }
                            if let content = delta.content { liveReply.append(content) }
                        }
                        if stream.done { break }
                    }
                    guard id == token, !Task.isCancelled else { return }
                    try stream.validate(hasAnswer: liveReply.hasAnswerText, hasReasoning: !liveReply.reasoning.isEmpty, limit: limit)
                    usage = stream.usage
                    if apiSession != nil { serverTimings = stream.timings }
                }
                guard id == token, liveReply.hasAnswerText else { throw URLError(.badServerResponse) }
                let seconds = ContinuousClock.now.seconds(since: start)
                await liveReply.finish()
                guard id == token, !Task.isCancelled else { return }
                messages = turns + [Message(role: "assistant", content: liveReply.received, reasoning: liveReply.reasoning)]
                updateMetrics(server: serverTimings, usage: usage, coldStart: coldStart)
                draft = ""
                if let usage {
                    record(prompt: usage.prompt_tokens, generated: usage.completion_tokens,
                           cached: usage.prompt_tokens_details?.cached_tokens ?? 0,
                           seconds: seconds)
                }
                log(text("Chat response received", "Ответ получен"))
            } catch {
                if token == id {
                    interrupted = liveReply.interruptedText
                    liveReply.stop()
                    problem = protectionMessage(error)
                    if let failure = error as? InferenceGuard.Failure, failure != .cooldown { stop() }
                    else if mlxSession != nil && !(error is ModelCLI.Failure) && !(error is InferenceGuard.Failure) { stop() }
                }
            }
        }
    }
}

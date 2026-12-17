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

struct Message: Codable, Identifiable {
    let role: String
    let content: String
    let id = UUID()
    enum CodingKeys: String, CodingKey { case role, content }
}

private struct Completion: Decodable {
    struct Choice: Decodable { let message: Message }
    struct Usage: Decodable {
        struct Details: Decodable { let cached_tokens: Int? }
        let prompt_tokens: Int
        let completion_tokens: Int
        let prompt_tokens_details: Details?
    }
    let choices: [Choice]
    let usage: Usage?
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
    @Published var limit = 256
    @Published var status = RuntimeStatus(state: "stopped")
    @Published var problem = ""
    @Published var events: [String] = []
    @Published var session = Totals()
    @Published var lifetime = (try? JSONDecoder().decode(Totals.self,
        from: UserDefaults.standard.data(forKey: "Totals") ?? Data())) ?? Totals()
    @Published var messages: [Message] = []
    @Published var draft = ""
    @Published var asking = false
    @Published private(set) var child: Process?
    private var monitor: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var token = UUID()
    private let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()

    var ready: Bool { child?.isRunning == true && status.state == "ready" && status.port == 8003 }
    var label: String {
        switch status.state {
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
                             "Выберите доверенную сборку ZUN 0.1. Studio будет запускать её локальный движок.")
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
        child == nil && helper != nil && catalog.inspection != nil && !catalog.busy &&
            Self.models.contains(catalog.selection ?? "") && catalog.root != nil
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

    func start(_ catalog: Catalog) {
        guard canStart(catalog), let model = catalog.selection, let root = catalog.root, let url = helper,
              Self.profiles.contains(profile) else { return }
        let p = Self.process(url, ["start", model, "--" + profile])
        p.environment?["ZUN_MODELS"] = root.path
        p.terminationHandler = { [weak self] ended in
            Task { @MainActor in
                guard let self, self.child === ended else { return }
                if ended.terminationStatus != 0 && self.status.state != "stopping" {
                    self.problem = text("Runtime stopped. Check files, free memory and temperature.",
                                        "Движок остановился. Проверьте файлы, память и температуру.")
                }
                self.reset()
            }
        }
        problem = ""
        child = p
        status = RuntimeStatus(state: "loading", model: model, profile: profile)
        log(label + " · " + profile)
        monitor = Task {
            do {
                let existing = try await Self.readStatus(url)
                guard self.child === p, !Task.isCancelled else { return }
                guard existing.state == "stopped" else {
                    problem = text("Another ZUN server is active.", "Уже запущен другой сервер ZUN.")
                    reset()
                    return
                }
                try p.run()
                session = Totals()
                while !Task.isCancelled && p.isRunning {
                    try await Task.sleep(for: .seconds(ready ? 4 : 1))
                    let next = try? await Self.readStatus(url)
                    guard self.child === p, !Task.isCancelled, status.state != "stopping" else { return }
                    if let next, next.model == model, next.port == 8003 {
                        let changed = status.state != next.state
                        status = next
                        if changed { log(label) }
                    } else if status.state != "loading" {
                        status.state = "unknown"
                    }
                }
            } catch {
                guard self.child === p, !Task.isCancelled else { return }
                problem = error.localizedDescription
                reset()
            }
        }
    }

    private func reset() {
        monitor?.cancel()
        monitor = nil
        child = nil
        status = RuntimeStatus(state: "stopped")
        log(problem.isEmpty ? label : problem)
        clearChat()
    }

    func stop() {
        guard let p = child else { return }
        status.state = "stopping"
        monitor?.cancel()
        clearChat()
        // Only signal the process started here, never a server owned by another app.
        if p.isRunning { p.terminate() } else { reset() }
    }

    func clearChat() {
        token = UUID()
        request?.cancel()
        request = nil
        messages = []
        asking = false
        draft = ""
    }

    func clearTotals() {
        lifetime = Totals()
        UserDefaults.standard.removeObject(forKey: "Totals")
    }

    func send() {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ready, !asking, !prompt.isEmpty, let model = status.model, let url = helper else { return }
        let id = token
        let turns = messages + [Message(role: "user", content: prompt)]
        asking = true
        problem = ""
        request = Task {
            defer { if token == id { asking = false } }
            do {
                let live = try await Self.readStatus(url)
                guard token == id, ready, live.state == "ready", live.model == model, live.port == 8003
                else { throw URLError(.cannotConnectToHost) }
                var req = URLRequest(url: URL(string: Self.endpoint + "/chat/completions")!)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                struct Body: Encodable {
                    let model: String
                    let messages: [Message]
                    let reasoning_effort: String
                    let max_tokens: Int
                    let stream = false
                }
                req.httpBody = try JSONEncoder().encode(Body(model: model, messages: turns,
                                                            reasoning_effort: effort, max_tokens: limit))
                let start = Date()
                let (data, response) = try await http.data(for: req)
                guard id == token, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }
                let result = try JSONDecoder().decode(Completion.self, from: data)
                guard let answer = result.choices.first?.message else { throw URLError(.zeroByteResource) }
                messages = turns + [answer]
                draft = ""
                if let usage = result.usage {
                    let elapsed = Date().timeIntervalSince(start)
                    for target in [\Runtime.session, \Runtime.lifetime] {
                        self[keyPath: target].requests += 1
                        self[keyPath: target].seconds += elapsed
                        self[keyPath: target].prompt += usage.prompt_tokens
                        self[keyPath: target].cached += usage.prompt_tokens_details?.cached_tokens ?? 0
                        self[keyPath: target].generated += usage.completion_tokens
                    }
                    UserDefaults.standard.set(try JSONEncoder().encode(lifetime), forKey: "Totals")
                }
                log(text("Chat response received", "Ответ получен"))
            } catch {
                if token == id { problem = error.localizedDescription }
            }
        }
    }
}

import AppKit
import SwiftUI

enum WebLookup: String, CaseIterable {
    case off, auto, once
    var title: String {
        switch self {
        case .off: return "Без поиска"
        case .auto: return "Авто"
        case .once: return "Искать один раз"
        }
    }

    func query(_ prompt: String, attached: Bool) -> String? {
        guard self != .off, !attached, !prompt.isEmpty, prompt.count <= 400,
              !prompt.contains(where: \.isNewline), !prompt.contains("```") else { return nil }
        if self == .once { return prompt }
        let pattern = #"(?i)\b(сегодня|сейчас|новост[ьи]|свежие|актуальн\p{L}*|последн(яя|ие|ий)|погода|курс валют|найди в интернете|поищи|latest|today|news|current|weather|search the web)\b"#
        return prompt.range(of: pattern, options: .regularExpression) == nil ? nil : prompt
    }
}

struct LookupSource: Codable {
    let address: String
    var title: String?
    var headline: String {
        let line = (title ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? (url?.host ?? "") : String(line.prefix(160))
    }
    var url: URL? {
        guard let value = URL(string: address), ["http", "https"].contains(value.scheme?.lowercased() ?? ""),
              value.user == nil, value.password == nil, value.host?.isEmpty == false else { return nil }
        return value
    }
}

// A local integration is opt-in. Never infer one from a source checkout.
struct WorkspaceInstallation {
    let root, python: URL

    static func resolve(in support: URL) -> Self? {
        let fs = FileManager.default
        let source = support.appendingPathComponent("Source")
        let python = support.appendingPathComponent("venv/bin/python")
        guard let target = try? fs.destinationOfSymbolicLink(atPath: source.path),
              target.hasPrefix("/"), fs.isExecutableFile(atPath: python.path) else { return nil }
        let root = source.resolvingSymlinksInPath()
        let script = root.appendingPathComponent("scripts/workspace/server.py")
        guard script.resolvingSymlinksInPath().path == script.path,
              (try? script.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              fs.isReadableFile(atPath: script.path) else { return nil }
        return Self(root: root, python: python)
    }

    #if ZUN_WORKSPACE_TEST
    static let current: Self? = nil
    #else
    static let current = resolve(in: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ZUN/Workspace"))
    #endif
}
var hasWorkspace: Bool { WorkspaceInstallation.current != nil }

@MainActor
final class WorkspaceChat {
    static let shared = WorkspaceChat()
    #if ZUN_WORKSPACE_TEST
    var endpoint = URL(string: "http://127.0.0.1:1")!
    #else
    private let endpoint = URL(string: "http://127.0.0.1:8001")!
    #endif
    var completionURL: URL { endpoint.appendingPathComponent("v1/chat/completions") }
    let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.timeoutIntervalForResource = 1800
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()
    private var child: Process?
    private var recoverChild = false
    private var lastRecovery: ContinuousClock.Instant?
    var presentChat: (() -> Void)?
    var presentBrowser: (() -> Void)?
    var presentDashboard: (() -> Void)?
    private var connecting = false
    private var draining = false
    private weak var drainAccepted: Process?
    private let owner = UUID().uuidString
    var ownsServer: Bool { child?.isRunning == true }
    var blocksRestart: Bool { connecting || draining || ownsServer }
    private var canRecover: Bool { recoverChild && !blocksRestart && child != nil }
    #if ZUN_WORKSPACE_TEST
    func attachServerFixture(_ process: Process) {
        precondition(child == nil && process.isRunning)
        child = process
        recoverChild = true
    }
    var fixtureCanRecover: Bool { canRecover }
    #endif
    func acceptsBrowserRequest(_ request: String) -> Bool {
        if ownsServer { return true }
        let marker = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ZUN/Workspace/browser-request")
        guard request.count == 24, request.allSatisfy(\.isHexDigit),
              let info = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let date = info.contentModificationDate, abs(date.timeIntervalSinceNow) < 10,
              (try? String(contentsOf: marker, encoding: .utf8)) == request else { return false }
        try? FileManager.default.removeItem(at: marker)
        return true
    }
    struct Health: Decodable {
        let service: String
        let online, busy, ready: Bool
        let openBrowser: String?
    }
    func health() async -> Health? {
        let url = endpoint.appendingPathComponent("health")
        let request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:2)
        guard let (data, response) = try? await http.data(for:request),
              response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              let info = try? JSONDecoder().decode(Health.self,from:data),
              info.service == "zun-workspace", info.online else { return nil }
        return info
    }
    func stopServer() async throws {
        try await drainServer {
            _ = try await control("drain", parameters:["owner":owner])
        }
    }

    func drainServer(_ request: () async throws -> Void) async throws {
        guard !connecting, !draining, let managed = child, managed.isRunning, drainAccepted !== managed else {
            throw URLError(.cannotConnectToHost)
        }
        // Health can go offline and the child can exit before the HTTP reply arrives.
        draining = true
        defer { draining = false }
        do { try await request() }
        catch {
            // Only a confirmed refusal means the server will keep serving.
            // A lost reply can precede the scheduled exit of an accepted drain.
            if child === managed && !(error is DrainRefused) { recoverChild = false }
            throw error
        }
        guard child === managed else { throw URLError(.cancelled) }
        drainAccepted = managed
        recoverChild = false
    }

    func yieldToLocalModel() async throws {
        guard let managed = child, managed.isRunning, !connecting,
              let state = await health(), !state.busy, child === managed else {
            throw ModelCLI.Failure(error: text("Wait for the local API to finish.", "Дождитесь завершения работы локального API."))
        }
        // The server checks its owner token and queue under the same drain operation.
        try await stopServer()
        let deadline = ContinuousClock.now + .seconds(15)
        while managed.isRunning {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func recoverExitedServer() {
        guard canRecover else { return }
        recoverChild = false
        // Never loop on a broken installation or restart a slow but live server.
        let now = ContinuousClock.now
        if let lastRecovery, now - lastRecovery < .seconds(60) { return }
        lastRecovery = now
        open(serverOnly: true)
    }

    struct ModelList: Decodable {
        struct Entry: Decodable {
            let id: String
            let loaded: Bool?
            var context_length: Int? = nil
        }
        let data: [Entry]
        func resolve(_ preference: String) -> WorkspaceEngine? {
            let ids = Set(data.compactMap { row -> String? in
                guard let engine = WorkspaceEngine.allCases.first(where: { $0.modelID == row.id }),
                      !engine.windows(upTo: row.context_length ?? engine.maxTokens).isEmpty else { return nil }
                return row.id
            })
            let loaded = WorkspaceEngine.allCases.first { engine in
                data.contains { $0.id == engine.modelID && $0.loaded == true }
            }
            let engine = WorkspaceEngine.resolve(preference, loaded: loaded,
                metal: ids.contains(WorkspaceEngine.metal.modelID), omlx: ids.contains(WorkspaceEngine.omlx.modelID))
            return ids.contains(engine.modelID) ? engine : nil
        }
    }
    private func availableEngine(_ preference: String = "auto") async -> WorkspaceEngine? {
        let url = endpoint.appendingPathComponent("v1/models")
        guard let (data, response) = try? await http.data(for:
            URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)),
              response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              let models = try? JSONDecoder().decode(ModelList.self, from: data) else { return nil }
        return models.resolve(preference)
    }

    func lookup(_ query: String) async throws -> (context: String, sources: [LookupSource]) {
        let data = try await control("search", parameters: ["query": query])
        let rows = try JSONDecoder().decode([[String]].self, from: data)
        var sources = [LookupSource]()
        var excerpts = [String]()
        for row in rows.prefix(5) where row.count >= 2 {
            // Older servers join the page title and excerpt with ": ".
            let heading = row.count > 2 ? row[2] : row[1].range(of: ": ").map { String(row[1][..<$0.lowerBound]) }
            let source = LookupSource(address: row[0], title: heading.map { String($0.prefix(160)) })
            guard let host = source.url?.host else { continue }
            sources.append(source)
            excerpts.append("[\(sources.count)] \(host): \(row[1].prefix(1100))")
        }
        guard !sources.isEmpty else { throw URLError(.badServerResponse) }
        return (excerpts.joined(separator: "\n"), sources)
    }

    struct Budget: Encodable {
        let model: String
        let messages: [Message]
    }
    func resolveEngine(_ preference: String) async throws -> WorkspaceEngine {
        guard await health() != nil else {
            throw ModelCLI.Failure(error: "Сервер ZUN недоступен. Нажмите «Запустить».")
        }
        guard let engine = await availableEngine(preference) else {
            throw ModelCLI.Failure(error: text("The selected Qwen4 engine is unavailable. Check the model and engine.",
                                               "Выбранный движок Qwen4 недоступен. Проверьте модель и движок."))
        }
        return engine
    }
    func context(_ messages: [Message], model: String, photo: ChatPhoto? = nil) async throws -> [Message] {
        try Task.checkCancellation()
        var request = URLRequest(url: endpoint.appendingPathComponent("ui/budget"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = try JSONEncoder().encode(Budget(model: model, messages: messages))
        request.httpBody = try photo?.attach(to: body) ?? body
        let (data, response) = try await http.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 400 {
            throw ModelCLI.Failure(error: "Вопрос не помещается в контекст. Сократите его или увеличьте окно.")
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let drop = try? JSONDecoder().decode(Int.self, from: data) else { throw URLError(.badServerResponse) }
        return try Self.contextSuffix(messages, dropping: drop)
    }

    static func contextSuffix(_ messages: [Message], dropping drop: Int) throws -> [Message] {
        // The budget counts messages after the optional system instruction.
        let first = messages.first?.role == "system" ? 1 : 0
        guard drop >= 0, drop.isMultiple(of: 2), drop < messages.count - first,
              messages.last?.role == "user" else { throw URLError(.badServerResponse) }
        guard drop > 0 else { return messages }
        return Array(messages.prefix(first) + messages.dropFirst(first + drop))
    }

    func open(browser: Bool = false, section: String? = nil, serverOnly: Bool = false, warmup: Bool = false,
              completion: (() -> Void)? = nil) {
        guard let install = WorkspaceInstallation.current, !connecting, !draining else { completion?(); return }
        connecting = true
        Task {
            defer { connecting = false; completion?() }
            if await health() == nil {
                // A failed health probe does not transfer ownership to a new process.
                guard !ownsServer else { return }
                guard GGUFModel.portAvailable(8001) else {
                    let alert = NSAlert()
                    alert.messageText = text("Local port 8001 is in use.", "Порт 8001 занят другим сервером.")
                    alert.runModal()
                    return
                }
                let process = Process()
                let worker = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/zun-qwen4")
                process.environment = ProcessInfo.processInfo.environment.merging([
                    "ZUN_WORKSPACE_OWNER": owner, "ZUN_Q4_WORKER": worker.path
                ]) { _,new in new }
                process.executableURL = install.python
                process.currentDirectoryURL = install.root
                process.arguments = ["-IB", "scripts/workspace/server.py", "--embedded"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    child = process
                    recoverChild = false
                    for _ in 0..<50 {
                        try await Task.sleep(for: .milliseconds(120))
                        if await availableEngine() != nil { break }
                        if !process.isRunning { break }
                    }
                    guard await health() != nil, await availableEngine() != nil else { throw URLError(.cannotConnectToHost) }
                    recoverChild = process.isRunning
                } catch {
                    let alert = NSAlert()
                    alert.messageText = text("Cannot open Qwen4", "Не удалось открыть Qwen4")
                    alert.informativeText = text("Check the local integration and port 8001.", "Проверьте локальное подключение и порт 8001.")
                    alert.runModal()
                    return
                }
            }
            if serverOnly { return }
            if browser { presentBrowser?(); return }
            if section == "statistics" { presentDashboard?(); return }
            presentChat?()
            if warmup {
                Task {
                    do {
                        let state = try await snapshot()
                        if state.canLoad { _ = try await control("warmup") }
                    } catch {
                        if let current = try? await snapshot(), current.busy || current.ready { return }
                        presentDashboard?()
                    }
                }
            }
        }
    }

    func snapshot() async throws -> WorkspaceMenu.Snapshot {
        let data = try await control("state")
        return try JSONDecoder().decode(WorkspaceMenu.Snapshot.self, from: data)
    }

    func control(_ op: String, parameters: [String:Any] = [:]) async throws -> Data {
        var parameters = parameters
        if op == "warmup" {
            let engine = try await resolveEngine(WorkspaceEngine.preference)
            parameters["model"] = engine.modelID
        }
        return try await postControl(op, parameters: parameters)
    }

    // A one-shot memory wait must never migrate to a different Auto target.
    struct DeferredWarmup {
        let engine: WorkspaceEngine
        let context: Int
        let mode: String
        var parameters: [String:Any] {
            ["model": engine.modelID, "if_idle": ["window": context, "mode": mode] as [String:Any]]
        }
    }

    func prepareWarmup(after wait: LaunchWait) async throws -> DeferredWarmup? {
        guard case let .workspace(expected, _, _) = wait.target else { return nil }
        let engine = try await resolveEngine(WorkspaceEngine.preference)
        guard engine == expected, !Task.isCancelled else { return nil }
        let state = try await snapshot()
        return wait.deferredWarmup(state)
    }

    func warmup(_ plan: DeferredWarmup) async throws {
        // Legacy servers ignore extra fields on "warmup". Never retry without the condition.
        _ = try await postControl("warmup-if-idle", parameters: plan.parameters)
    }

    struct DrainRefused: Error {}

    private func postControl(_ op: String, parameters: [String:Any]) async throws -> Data {
        let loading = op == "warmup" || op == "warmup-if-idle"
        var request = URLRequest(url: endpoint.appendingPathComponent("ui/" + op), timeoutInterval: loading ? 270 : op == "search" ? 25 : 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: parameters)
        let (data, response) = try await http.data(for: request)
        if op == "drain", response.url == request.url, (response as? HTTPURLResponse)?.statusCode == 409 {
            throw DrainRefused()
        }
        guard response.url == request.url, (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    func stop() {
        recoverChild = false
        if child?.isRunning == true { child?.terminate() }
    }

}

@MainActor
struct WorkspaceMenu: View {
    struct Snapshot: Decodable {
        struct Usage: Decodable {
            let requests, prompt, completion, measured: Int
            var menuTotals: Totals? {
                guard requests > 0, requests == measured, completion >= 0 else { return nil }
                return Totals(requests: requests, generated: completion)
            }
        }
        let session, totals: Usage?
        let active, idle_minutes: Int?
        let ready, busy: Bool
        let mode: String
        let gpu: Double?
        let ram, speed: Double?
        let waiting: Int?
        let free: Double
        let window: Int?
        let model: String?
        let limits: [String:Int]?
        var loadedEngine: WorkspaceEngine? {
            ready ? WorkspaceEngine.allCases.first { $0.modelID == model } : nil
        }
        func windows(for engine: WorkspaceEngine) -> [Int] {
            guard let limits else { return engine == .metal ? engine.windows : [] }
            return engine.windows(upTo: limits[engine.modelID] ?? 0)
        }
        func supports(_ engine: WorkspaceEngine) -> Bool { !windows(for: engine).isEmpty }
        func engine(for preference: String) -> WorkspaceEngine {
            WorkspaceEngine.resolve(preference, loaded: loadedEngine, metal: supports(.metal), omlx: supports(.omlx))
        }
        var selected: WorkspaceEngine { engine(for: WorkspaceEngine.preference) }
        var launchTarget: LaunchWait.Target {
            let engine = selected
            return .workspace(engine: engine, context: context(for: engine), mode: mode)
        }
        func context(for engine: WorkspaceEngine) -> Int {
            let options = windows(for: engine)
            return (options.last(where: { $0 * 1024 <= (window ?? 131072) }) ?? options.first ?? 0) * 1024
        }
        struct LaunchMemory: Decodable {
            let available, required: Int64
        }
        let launch_memory: LaunchMemory?
        var launchMemory: LaunchMemory? {
            guard supports(selected), !ready, !busy, (waiting ?? 0) == 0, let launch_memory,
                  launch_memory.available >= 0, launch_memory.required > 0 else { return nil }
            return launch_memory
        }
        let `guard`: String?
        var canLoad: Bool { supports(selected) && !ready && !busy && (waiting ?? 0) == 0 && self.guard == nil }
        var canUnload: Bool { ready && !busy && (waiting ?? 0) == 0 }
        var canChangeProfile: Bool {
            supports(.metal) && !busy && (waiting ?? 0) == 0 && (!ready || loadedEngine == .metal)
        }
        var shortNotice: String? {
            guard let reason = self.guard else { return nil }
            guard let memory = launchMemory, memory.required > memory.available else { return reason }
            let missing = Double(memory.required - memory.available) / Double(gib)
            let amount = (ceil(missing * 100) / 100).formatted(.number.precision(.fractionLength(2)))
            return text("Free up \(amount) GiB to start", "Для запуска освободите \(amount) ГиБ")
        }
        var contextLabel: String {
            let tokens = context(for: selected)
            guard tokens > 0 else { return text("Engine unavailable", "Движок недоступен") }
            let context = tokens == 1048576 ? "1M" : "\(tokens / 1024)K"
            return text("Context \(context) · up to 4096 reply tokens", "Контекст \(context) · ответ до 4096 токенов")
        }
        var status: String {
            if busy { return ready ? text("Generating", "Генерация") : text("Loading model…", "Загрузка модели…") }
            if !supports(selected) { return selected.title + text(" unavailable", " недоступен") }
            if !ready && self.guard != nil { return text("Launch paused", "Запуск приостановлен") }
            if ready, let loadedEngine {
                return text("Loaded · ", "В памяти · ") + loadedEngine.title + (loadedEngine == selected ? "" : " → " + selected.title)
            }
            return ready ? text("Loaded", "В памяти") : text("On demand", "Запуск по запросу")
        }
    }
    let chat: WorkspaceChat
    @AppStorage(WorkspaceEngine.key) private var preference = "auto"
    #if ZUN_WORKSPACE_TEST
    var fixture: Snapshot?
    var offlineFixture = false
    #endif
    let action: (StudioPanel.Action) -> Void
    @ObservedObject private var transfer = UpdateTransfer.shared
    @ViewState private var live: Snapshot?
    @ViewState private var problem = ""
    @ViewState private var changing = false
    @ViewState private var checked = false
    @ViewState private var switching = false
    @ViewState private var online = false

    private func refresh() async {
        let connected = await chat.health() != nil
        let snapshot = connected ? try? await chat.snapshot() : nil
        guard !Task.isCancelled, !switching else { return }
        online = connected
        live = snapshot
        checked = true
    }

    private func toggleServer() {
        guard !switching && !changing else { return }
        switching = true
        problem = ""
        Task {
            if online {
                do {
                    try await chat.stopServer()
                    for _ in 0..<40 {
                        if !chat.ownsServer { break }
                        try await Task.sleep(for: .milliseconds(150))
                    }
                    if chat.ownsServer { problem = text("Server shutting down…", "Сервер завершает работу…") }
                } catch { problem = text("Server busy or unavailable. Try again later.", "Сервер занят или недоступен. Повторите позже.") }
            } else {
                await withCheckedContinuation { done in
                    chat.open(serverOnly: true) { done.resume() }
                }
            }
            switching = false
            await refresh()
        }
    }

    private func run(_ op: String, _ parameters: [String:Any] = [:]) {
        changing = true
        problem = ""
        Task {
            defer { changing = false }
            do {
                _ = try await chat.control(op, parameters: parameters)
                await refresh()
            } catch {
                await refresh()
                if live?.guard == nil {
                    problem = text("Command failed. Check the server and try again.",
                                   "Не удалось выполнить команду. Проверьте сервер и повторите.")
                }
            }
        }
    }

    private func icon(_ symbol: String, _ title: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                .frame(width: 29, height: 29).contentShape(Circle())
        }.buttonStyle(PanelButton()).help(title).accessibilityLabel(title)
    }

    private var serverStatus: String {
        if !checked { return text("Checking…", "Проверка…") }
        if switching { return online ? text("Stopping…", "Выключение…") : text("Starting…", "Запуск…") }
        if online && !chat.ownsServer { return text("External server", "Внешний сервер") }
        return online ? text("Server running", "Сервер работает") : text("Server off", "Сервер выключен")
    }

    private func modelStatus(_ state: Snapshot) -> some View {
        let title = state.ready ? text("Unload model", "Выгрузить модель") : text("Load model", "Загрузить модель")
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(state.status).foregroundStyle(PanelStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    run(state.ready ? "stop" : "warmup")
                } label: {
                    Label(state.ready ? text("Unload", "Выгрузить") : text("Load", "Загрузить"),
                          systemImage: state.ready ? "stop.fill" : "play.fill")
                        .font(.chat(12, weight: .medium)).fixedSize().padding(.horizontal, 6).frame(height: 27)
                }.buttonStyle(PanelButton()).help(title).accessibilityLabel(title)
                    .disabled(changing || switching || !(state.canLoad || state.canUnload))
            }
            if let reason = state.shortNotice {
                Label(reason, systemImage: "exclamationmark.circle").fixedSize(horizontal: false, vertical: true)
                    .help(state.guard ?? reason)
            } else if state.ready {
                HStack {
                    if let speed = state.speed, speed.isFinite, speed > 0 {
                        Text(text("Last reply: ", "Последний ответ: ") +
                             speed.formatted(.number.precision(.fractionLength(1))) + text(" tok/s", " ток/с"))
                    }
                    if let gpu = state.gpu, gpu.isFinite, gpu >= 0 {
                        Spacer(minLength: 0)
                        Text("GPU \(gpu, specifier: "%.0f") °C")
                    }
                }.monospacedDigit().foregroundStyle(PanelStyle.muted)
            }
        }.font(.chat(12))
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                PanelFox()
                Text("ZUN").font(.chat(14, weight: .semibold))
                Text(serverStatus)
                    .font(.chat(12)).foregroundStyle(PanelStyle.muted).lineLimit(1)
                    .help("Workspace · 127.0.0.1:8001")
                Spacer()
                let power = online ? text("Stop server", "Выключить сервер") : text("Start server", "Включить сервер")
                Button(action: toggleServer) {
                    ZStack {
                        if switching || !checked { ProgressView().controlSize(.small) }
                        else { Image(systemName: "power").font(.system(size: 14, weight: .medium)) }
                    }.frame(width: 29, height: 29).contentShape(Circle())
                }.buttonStyle(PanelButton())
                    .disabled(!checked || switching || changing || (online && (!chat.ownsServer || live == nil || live?.busy == true || (live?.waiting ?? 0) > 0)))
                    .accessibilityLabel(power)
                    .help(online && !chat.ownsServer ? text("Server started outside ZUN", "Сервер запущен вне ZUN") :
                          live?.busy == true || (live?.waiting ?? 0) > 0 ? text("Wait for requests to finish", "Дождитесь завершения запросов") : power)
                icon("ellipsis", text("All commands", "Все команды ZUN")) { action(.more) }
                    .overlay(alignment: .topTrailing) {
                        if transfer.release != nil { Circle().fill(.white).frame(width: 6, height: 6).allowsHitTesting(false) }
                    }
            }
            Divider()
            HStack(spacing: 6) {
                Button { action(.library) } label: {
                    HStack(spacing: 5) {
                        Text("Qwen4 35B · A3B").font(.chat(13, weight: .semibold))
                        Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain).help(text("Models", "Модели"))
                    .accessibilityLabel(text("Models", "Модели")).accessibilityValue("Qwen4 35B A3B")
                Spacer(minLength: 0)
                if let live {
                    WorkspaceEngineMenu(state: live, action: run).disabled(changing || switching)
                }
            }
            if let live {
                VStack(spacing: 9) {
                    modelStatus(live)
                    if let waiting = live.waiting, waiting > 0 { Text(text("Queued: \(waiting)", "В очереди: \(waiting)")) }
                    if live.engine(for: preference) == .metal && live.supports(.metal) && (!live.ready || live.loadedEngine == .metal) {
                    HStack(spacing: 2) {
                        ForEach(SmartSelect.Mode.allCases, id: \.self) { mode in
                            let selected = live.mode == mode.wireName
                            Button {
                                if !selected { run("mode", ["mode": mode.wireName]) }
                            } label: {
                                Text(mode.compactTitle).font(.chat(12, weight: .medium)).lineLimit(1)
                                    .foregroundStyle(selected ? Color.white : PanelStyle.muted)
                                    .frame(maxWidth: .infinity, minHeight: 24)
                                    .background(selected ? PanelStyle.raised : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                    .contentShape(Rectangle())
                            }.buttonStyle(PanelButton()).accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }.padding(.vertical, 2)
                        .disabled(changing || !live.canChangeProfile)
                    if live.ready { Text(text("Changing the profile unloads the model.", "Смена профиля выгрузит модель.")) }
                    } else {
                        Text(live.contextLabel).foregroundStyle(.secondary)
                    }
                }.font(.caption).controlSize(.small).disabled(switching)
            } else if checked && !switching {
                Text(online ? text("Model status unavailable", "Нет данных о модели") :
                     text("Opening chat starts the local server.", "При открытии чата запустится локальный сервер."))
                    .font(.chat(12)).foregroundStyle(PanelStyle.muted)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button { action(.workspace) } label: {
                    Label(text("Open chat", "Открыть чат"), systemImage: "bubble.left").frame(maxWidth: .infinity, minHeight: 34)
                }.buttonStyle(PanelButton(primary: true)).keyboardShortcut("o")
                icon("globe", text("Web chat", "Веб-чат")) { action(.browser) }
                icon("gearshape", text("Settings", "Настройки")) { action(.settings) }
            }
            if transfer.percent != nil { UpdateRow() }
            if !problem.isEmpty { Label(problem, systemImage: "exclamationmark.circle").font(.caption) }
        }.menuSurface()
        .task {
            #if ZUN_WORKSPACE_TEST
            if offlineFixture { checked = true; return }
            if let fixture { live = fixture; online = true; checked = true; return }
            #endif
            while !Task.isCancelled {
                if !changing && !switching { await refresh() }
                do { try await Task.sleep(for:.seconds(2)) } catch { break }
            }
        }
    }
}

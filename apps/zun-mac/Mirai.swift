import Foundation
import Metal

enum Mirai {
    enum Window: Int, CaseIterable {
        case standard = 131072, extended = 262144
        var title: String { "\(rawValue / 1024)K" }
        static let key = "miraiDesktopWindow"
        static var selected: Self { Self(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .standard }
    }
    static let minimumAvailable: Int64 = 22 * gib
    enum DesktopState {
        case idle, occupied, unknown

        static func read(status: Int, data: Data) -> Self {
            struct Health: Decodable {
                struct Pool: Decodable { let loaded_count: Int }
                let status: String
                let engine_pool: Pool?
            }
            guard let health = try? JSONDecoder().decode(Health.self, from: data) else { return .unknown }
            if health.status == "loading" { return .occupied }
            guard status == 200, health.status == "healthy",
                  let count = health.engine_pool?.loaded_count, count >= 0 else { return .unknown }
            return count == 0 ? .idle : .occupied
        }
    }

    @MainActor static func checkDesktop() async throws {
        guard !GGUFModel.portAvailable(8002) else { return }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 2
        let session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "http://127.0.0.1:8002/health")!
        let unknown = ModelCLI.Failure(error: text("Cannot verify oMLX on port 8002. Check the server before starting Qwen4.",
                                                   "Не удалось проверить oMLX на порту 8002. Проверьте сервер перед запуском Qwen4."))
        var data = Data()
        let status: Int
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard response.url == url, let http = response as? HTTPURLResponse else { throw unknown }
            status = http.statusCode
            for try await byte in bytes {
                guard data.count < 65536 else { throw unknown }
                data.append(byte)
            }
        } catch { throw unknown }
        switch DesktopState.read(status: status, data: data) {
        case .idle: return
        case .occupied:
            throw ModelCLI.Failure(error: text("Unload the model in oMLX before starting Qwen4.",
                                              "Перед запуском Qwen4 выгрузите модель в oMLX."))
        case .unknown: throw unknown
        }
    }
    static func launchPlan(model: String, free: Int64, window: Window = .standard) -> ServerPlan {
        let available = Double(free) / Double(gib)
        let required = Double(minimumAvailable) / Double(gib)
        return ServerPlan(status: free >= minimumAvailable ? "PREFLIGHT_OK" : "BLOCKED",
                          model: model, server: nil,
                          memory_estimate: .init(estimated_available_gib: available,
                            scenarios: [.init(context: window.rawValue, budget_gib: required, margin_gib: available - required)]),
                          problems: [])
    }
    static let standard = "Qwen4-35B-A3B-M"
    static let names = [standard, "Qwen4-35B-A3B-Mirai-M", "Qwen4-35B-A3B-Uncensored-Mirai-M"]
    static let revision = "4d3b9b022df37ee41034b8bf0f52a42b442197ec"
    static let assets: [InklingSource.Asset] = [
        .init(name: "config.json", size: 168620, hash: "4ee21668f5a4d67b8984348008f78f328a2227cfe56e052dbfb1b35a8d18b880"),
        .init(name: "speculator/config.json", size: 18207, hash: "eedd17e2bcbef91d23f0b06ff740edc9eeb17540e25b376697ad4f847a9212f9"),
        .init(name: "speculator/shapes.json", size: 233, hash: "bfb414769a0d8ec992a12b0fac12544711da31b74f92d528645f4f4ada003055"),
        .init(name: "tokenizer.json", size: 13305274, hash: "acfb8b5f1aefe5b6705cb33f4bd82e0525efcd6c26658f26a15397696983262e"),
        .init(name: "speculator/model.safetensors", size: 115622302, hash: "d3f19b3b6451b06fdd5df69480494610614ec8a53aee52cb15602725f4d60cff"),
        .init(name: "model.safetensors", size: 31406873566, hash: "42035f6c0544fac44b3aebed1407c71d4528b13b0bcc540eac927265b1e7ce37")
    ]
    static let total = assets.reduce(Int64(0)) { $0 + $1.size }
    // The device and signed helper are fixed for this app session. SwiftUI
    // consults availability on each streamed update, including from the menu.
    static let worker: URL? = {
        guard #available(macOS 27, *), ProcessInfo.processInfo.physicalMemory >= 32 << 30,
              MTLCreateSystemDefaultDevice() != nil else { return nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/zun-qwen4")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    static func plan(_ folder: URL, window: Window = .standard) throws -> ServerPlan {
        try validate(folder)
        return try currentPlan(model: folder.lastPathComponent, window: window)
    }

    static func validate(_ folder: URL) throws {
        guard names.contains(folder.lastPathComponent) else { throw InklingSource.Failure.integrity }
        for asset in assets {
            let file = folder.appendingPathComponent(asset.name)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard file.resolvingSymlinksInPath().standardizedFileURL == file.standardizedFileURL,
                  values.isRegularFile == true, values.fileSize == Int(asset.size) else {
                throw InklingSource.Failure.integrity
            }
            if asset.size < 1 << 20 { try asset.verify(file) }
        }
        let encoding = folder.appendingPathComponent("encoding.json")
        guard encoding.resolvingSymlinksInPath().standardizedFileURL == encoding.standardizedFileURL,
              try encoding.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw InklingSource.Failure.integrity
        }
    }

    static func currentPlan(model: String, window: Window = .standard) throws -> ServerPlan {
        guard let free = estimatedFreeRAM() else { throw InferenceGuard.Failure.memory }
        return launchPlan(model: model, free: free, window: window)
    }

    static func arguments(folder: URL, mode: SmartSelect.Mode, window: Window = .standard) -> [String] {
        var args = ["server", "--host", "127.0.0.1", "--port", "8003", "--model", folder.path,
                "--prefix-cache", "--q4-lab", mode.wireName, "--desktop-session", "--zun-session-key"]
        if window == .extended { args += ["--desktop-context", String(window.rawValue)] }
        return args
    }
}

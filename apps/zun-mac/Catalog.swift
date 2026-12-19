import AppKit
import SwiftUI

private let russian = Locale.preferredLanguages.first?.hasPrefix("ru") == true
func text(_ en: String, _ ru: String) -> String { russian ? ru : en }
let gib: Int64 = 1 << 30

func memory(_ bytes: Int64) -> String {
    let value = (Double(bytes) / Double(gib)).formatted(.number.precision(.fractionLength(2)))
    return value + text(" GiB", " ГиБ")
}

struct ModelFolder: Decodable, Identifiable {
    let name: String
    let missing: [String]
    var id: String { name }
}

struct Weights: Decodable {
    let fileBytes: Int64
    let tensors: Int
}

struct Estimate: Decodable {
    struct Hybrid: Decodable {
        let sparseLayers: [Int]
        let deltaLayers: Int
    }
    let qwen4: Hybrid?
    let context: Int
    let weightsBytes, kvBytes, historyBytes, reserveBytes, totalBytes: Int64
}

struct Inspection: Decodable {
    let weights: Weights
    let estimate: Estimate?
}

// Keep all model parsing in the bundled Rust executable. Never invoke a shell.
struct ModelCLI {
    struct Failure: Decodable, LocalizedError {
        let error: String
        var errorDescription: String? { error }
    }

    let directory: URL?

    private func run<T: Decodable>(_ args: [String]) throws -> T {
        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/zun")
        process.arguments = args
        if let directory {
            var environment = ProcessInfo.processInfo.environment
            environment["ZUN_MODELS"] = directory.path
            process.environment = environment
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.qualityOfService = .utility
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if process.terminationStatus != 0 {
            throw (try? decoder.decode(Failure.self, from: data))
                ?? Failure(error: text("ZUN command failed", "Ошибка команды ZUN"))
        }
        return try decoder.decode(T.self, from: data)
    }

    func root() throws -> URL {
        struct Paths: Decodable { let models: String }
        let paths: Paths = try run(["paths"])
        return URL(fileURLWithPath: paths.models, isDirectory: true)
    }

    func list() throws -> [ModelFolder] { try run(["ls"]) }

    func inspect(_ name: String) throws -> Inspection {
        try run(["inspect", name, "--with-plan"])
    }
}

@MainActor
final class Catalog: ObservableObject {
    @Published private(set) var root: URL?
    @Published private(set) var models: [ModelFolder] = []
    @Published private(set) var selection: String?
    @Published private(set) var inspection: Inspection?
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    let capacity = max(1, Int(ProcessInfo.processInfo.physicalMemory / UInt64(gib)))
    @Published var budget: Double
    private var revision = 0

    init() {
        budget = min(20, Double(capacity))
    }

    var current: ModelFolder? { models.first { $0.name == selection } }
    @Published private(set) var serverMode = false
    @Published private(set) var ggufs: [GGUFModel] = []
    @Published private(set) var gguf: GGUFModel?
    func selectGGUF(_ model: GGUFModel) {
        guard !busy, ggufs.contains(where: { $0.id == model.id }) else { return }
        revision += 1
        gguf = model
        serverMode = true
        selection = model.title + ".gguf"
        inspection = nil
        message = nil
    }
    var serverTitle: String {
        gguf?.title ?? (selection == Runtime.models[1] ? "Qwen4 · 35B A3B" : "Inkling Mini · ZUN Q4")
    }
    var localModel: String? {
        guard !serverMode, let selection, selection == Runtime.models[0] || selection == InklingSource.folder else { return nil }
        return selection
    }
    var localTitle: String {
        localModel == InklingSource.folder ? "Inkling Mini · M" : "Inkling Mini · ZUN Q4"
    }
    @Published private(set) var hasAdapter = false
    var canAdapt: Bool { localModel == InklingSource.folder && hasAdapter && inspection != nil && !busy }
    @Published var libraryOpen = false
    var openSearch = false
    @Published private(set) var progress: Double?
    @Published private(set) var downloadError = ""
    private var transfer: Task<Void, Never>?
    private var transferID = UUID()

    @Published private(set) var downloadName = ""
    private(set) var downloadSize = InklingSource.total
    func download(_ variant: GGUFVariant? = nil) {
        guard let root, transfer == nil, !busy else { return }
        let id = UUID()
        transferID = id
        downloadName = variant?.asset.name ?? InklingSource.folder
        downloadSize = variant?.asset.size ?? InklingSource.total
        progress = 0
        downloadError = ""
        transfer = Task(priority: .utility) {
            defer { transfer = nil; progress = nil }
            do {
                try await InklingSource.install(at: root, variant: variant) { value in
                    Task { @MainActor in
                        guard self.transferID == id, let old = self.progress else { return }
                        self.progress = max(old, value)
                    }
                }
                if self.root == root {
                    if let variant {
                        let file = root.appendingPathComponent(variant.folder).appendingPathComponent(variant.asset.name)
                        let model = try GGUFModel.inspect(file)
                        ggufs.removeAll { $0.id == model.id }
                        ggufs.insert(model, at: 0)
                    } else { refresh() }
                }
            } catch {
                if !Task.isCancelled { downloadError = error.localizedDescription }
            }
        }
    }
    func cancelDownload() { transfer?.cancel() }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = root
        panel.message = text("Choose the folder containing model folders.",
                             "Выберите каталог с папками моделей.")
        if panel.runModal() == .OK, let url = panel.url {
            refresh(directory: url)
        }
    }

    func refresh(directory: URL? = nil) {
        let cli = ModelCLI(directory: directory ?? root)
        let previous = selection
        let previousFile = gguf?.id
        let server = serverMode
        revision += 1
        let id = revision
        busy = true
        message = nil
        inspection = nil
        models = []
        gguf = nil
        ggufs = []
        hasAdapter = false
        selection = nil
        serverMode = false
        Task {
            do {
                let path = try await Task.detached(priority: .utility) { try cli.root() }.value
                guard id == revision else { return }
                root = path
                let (entries, adapter, files) = try await Task.detached(priority: .utility) {
                    let dir = path.appendingPathComponent("Inkling-2-Mini-Uncensored-LoRA")
                    let found = ["adapter_model.safetensors", "adapter_config.json"].allSatisfy {
                        FileManager.default.isReadableFile(atPath: dir.appendingPathComponent($0).path)
                    }
                    return (try cli.list(), found, GGUFModel.scan(path))
                }.value
                guard id == revision else { return }
                hasAdapter = adapter
                models = entries
                ggufs = files
                busy = false
                if let previous = files.first(where: { $0.id == previousFile }) {
                    selectGGUF(previous)
                    return
                }
                let preferred = entries.first { $0.name == previous }
                    ?? entries.first { $0.name == Runtime.models[0] && $0.missing.isEmpty }
                    ?? entries.first { $0.missing.isEmpty } ?? entries.first
                if let preferred { select(preferred.name, server: previous == preferred.name && server) }
            } catch {
                guard id == revision else { return }
                message = error.localizedDescription
                busy = false
            }
        }
    }

    func select(_ name: String, server: Bool = false) {
        guard let entry = models.first(where: { $0.name == name }) else { return }
        gguf = nil
        revision += 1
        let id = revision
        serverMode = name == Runtime.models[1] || (server && name == Runtime.models[0])
        selection = name
        inspection = nil
        message = nil
        busy = entry.missing.isEmpty
        guard busy else { return }
        let cli = ModelCLI(directory: root)
        Task {
            do {
                let result = try await Task.detached(priority: .utility) { try cli.inspect(name) }.value
                guard revision == id else { return }
                inspection = result
            } catch {
                guard revision == id else { return }
                message = error.localizedDescription
            }
            busy = false
        }
    }
}

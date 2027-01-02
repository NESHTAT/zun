import AppKit
import CryptoKit
import Darwin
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
    let mlx: Bool?
    var id: String { name }
}

struct Weights: Decodable {
    let fileBytes: Int64
    let tensors: Int
    let shards: Int?
    let modelType: String?
    let bits: Int?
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

protocol ModelListing: Sendable {
    func root() async throws -> URL
    func list() async throws -> [ModelFolder]
}

// Keep all model parsing in the bundled Rust executable. Never invoke a shell.
struct ModelCLI: ModelListing {
    struct Failure: Decodable, LocalizedError {
        let error: String
        var errorDescription: String? { error }
    }

    let directory: URL?

    private func run<T: Decodable>(_ args: [String], limit: Int, timeout: Duration) async throws -> T {
        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/zun")
        process.arguments = args
        if let directory {
            var environment = ProcessInfo.processInfo.environment
            environment["ZUN_MODELS"] = directory.path
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice
        process.qualityOfService = .utility
        return try await Self.report(process, limit: limit, timeout: timeout)
    }

    static func report<T: Decodable>(_ process: Process, limit: Int, timeout: Duration) async throws -> T {
        // The bundled CLI writes successful JSON to stdout and errors to stderr.
        let data = try await DiagnosticReport.run(process, limit: limit, timeout: timeout, includeErrors: true)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if process.terminationStatus != 0 {
            throw (try? decoder.decode(Failure.self, from: data))
                ?? Failure(error: text("ZUN command failed", "Ошибка команды ZUN"))
        }
        return try decoder.decode(T.self, from: data)
    }

    func root() async throws -> URL {
        struct Paths: Decodable { let models: String }
        let paths: Paths = try await run(["paths"], limit: 64 * 1024, timeout: .seconds(5))
        return URL(fileURLWithPath: paths.models, isDirectory: true)
    }

    func list() async throws -> [ModelFolder] {
        try await run(["ls"], limit: 4 * 1024 * 1024, timeout: .seconds(30))
    }

    func inspect(_ name: String) async throws -> Inspection {
        try await run(["inspect", name, "--with-plan"], limit: 1024 * 1024, timeout: .seconds(60))
    }
}

// Match only freshly scanned entries. A saved preference is never a path to open.
struct LastModel {
    let defaults: UserDefaults
    private let key = "LastChatModel"

    private func identifier(_ url: URL, mode: String) -> Data {
        Data(SHA256.hash(data: Data((mode + "\0" + url.standardizedFileURL.path).utf8)))
    }

    func remember(_ url: URL, mode: String) {
        defaults.set(identifier(url, mode: mode), forKey: key)
    }

    enum Choice: Equatable {
        case gguf(String)
        case folder(String, server: Bool)
    }

    func restore(root: URL, files: [GGUFModel], entries: [ModelFolder]) -> Choice? {
        guard let saved = defaults.data(forKey: key) else { return nil }
        for file in files where identifier(file.file, mode: "gguf") == saved {
            return .gguf(file.id)
        }
        for entry in entries where entry.missing.isEmpty {
            let url = root.appendingPathComponent(entry.name)
            for server in [false, true] where identifier(url, mode: server ? "server" : "local") == saved {
                return .folder(entry.name, server: server)
            }
        }
        return nil
    }
}

@MainActor
final class Catalog: ObservableObject {
    private let lastModel = LastModel(defaults: .standard)
    @Published private(set) var root: URL?
    @Published private(set) var models: [ModelFolder] = []
    @Published private(set) var selection: String?
    @Published var optimized = false {
        didSet { if optimized != oldValue { selectionID = UUID() } }
    }
    @Published private(set) var inspection: Inspection?
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    let capacity = max(1, Int(ProcessInfo.processInfo.physicalMemory / UInt64(gib)))
    @Published var budget: Double
    private var revision = 0

    init() {
        budget = min(20, Double(capacity))
    }

    #if ZUN_WORKSPACE_TEST
    private(set) var workspaceEstimate: SmartSelect?
    @Published var previewProfile = false

    func useEmptyLibrary(_ directory: URL, available: Int64) {
        let ram = 24 * gib
        let disk = 80 * gib
        workspaceEstimate = SmartSelect(chip: "Apple Silicon", ram: ram, available: available, disk: disk,
            gpuCores: 16, options: SmartSelect.rank(ram: ram, available: available, disk: disk, cores: 16))
        models = []
        selection = nil
        serverMode = false
        root = directory
    }

    // Populate the view without scanning a folder, inspecting weights or starting a server.
    @Published var previewFree: Int64?
    func previewFiles(_ files: [GGUFModel]) { ggufs = files }
    func previewTransfer(_ fraction: Double?) {
        precondition(transfer == nil && suspended == nil)
        sample = nil
        speed = 0
        progress = nil
        transferDetail = ""
        downloadName = ""
        downloadSize = InklingSource.total
        guard let fraction, let variant = SmartSelect.candidates.first else { return }
        downloadName = variant.asset.name
        downloadSize = variant.asset.size
        progress = 0
        report(0, at: 0)
        report(fraction, at: 12)
    }
    func useWorkspaceFixture(server: Bool = false, miraiFree: Int64? = nil, fixtureRoot: URL? = nil) {
        gguf = nil
        previewFree = miraiFree
        workspaceEstimate = nil
        root = fixtureRoot
        let name = miraiFree == nil ? Runtime.models[0] : Mirai.standard
        models = [ModelFolder(name: name, missing: [], mlx: false)]
        selection = name
        serverMode = server
    }
    #endif

    var current: ModelFolder? { models.first { $0.name == selection } }
    @Published private(set) var serverMode = false
    // Reject browser commands composed against a previous selection, even for identical display names.
    private(set) var selectionID = UUID()
    private var beforeFermion: (id: UUID, optimized: Bool, server: Bool, name: String?,
                                gguf: GGUFModel?, inspection: Inspection?)?
    var fermionSelected: Bool { beforeFermion != nil }
    private var restoredSelection: UUID?
    var restoredFromFermion: Bool { selectionID == restoredSelection }

    // A verified external folder is a session selection, never a new library root.
    func beginFermion(expected: UUID) -> UUID? {
        guard expected == selectionID, !fermionSelected, !busy, progress == nil,
              !hasPausedTransfer, pendingSource == nil else { return nil }
        let id = UUID()
        beforeFermion = (id, optimized, serverMode, selection, gguf, inspection)
        optimized = false
        gguf = nil
        inspection = nil
        selection = nil
        serverMode = true
        selectionID = id
        return id
    }

    func endFermion(_ id: UUID) {
        guard let prior = beforeFermion, prior.id == id else { return }
        beforeFermion = nil
        guard selectionID == id else { return }
        optimized = prior.optimized
        serverMode = prior.server
        selection = prior.name
        gguf = prior.gguf
        inspection = prior.inspection
        selectionID = UUID()
        restoredSelection = selectionID
    }
    @Published private(set) var ggufs: [GGUFModel] = []
    @Published private(set) var indexed: [String] = []
    var mlx: Bool { gguf == nil && !mirai && indexed.contains(selection ?? "") }
    @Published private(set) var gguf: GGUFModel?
    var mirai: Bool {
        #if ZUN_WORKSPACE_TEST
        if previewFree != nil && selection == Mirai.standard { return true }
        #endif
        return gguf == nil && Mirai.names.contains(selection ?? "") && Mirai.worker != nil
    }
    var hasPowerMode: Bool { !optimized && (gguf != nil || mirai) }
    func selectGGUF(_ requested: GGUFModel, remember: Bool = true) {
        guard !fermionSelected, !busy, let model = ggufs.first(where: { $0.id == requested.id }) else { return }
        if remember { optimized = false; lastModel.remember(model.file, mode: "gguf") }
        revision += 1
        gguf = model
        selectionID = UUID()
        serverMode = true
        selection = model.title + ".gguf"
        inspection = nil
        message = nil
    }
    var serverTitle: String {
        if fermionSelected { return FermionSession.model }
        if mlx { return selection ?? "MLX" }
        return gguf?.title ?? (Mirai.names.contains(selection ?? "") ? "Qwen4 · 35B A3B" : "Inkling Mini · ZUN Q4")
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
    @Published var completedDownload: String?
    @Published var openSearch = false
    @Published var openWorkshop = false
    @Published var openLocalModels = false
    @Published private(set) var progress: Double?
    @Published private(set) var transferDetail = ""
    private var sample: (time: TimeInterval, bytes: Int64)?
    private var speed = 0.0
    private func report(_ value: Double, at now: TimeInterval) {
        guard let old = progress, value.isFinite, value >= old, downloadSize > 0 else { return }
        let fraction = min(1, value)
        let bytes = Int64((fraction * Double(downloadSize)).rounded())
        progress = fraction
        if let last = sample {
            let elapsed = now - last.time
            guard elapsed >= 0.5 || fraction == 1 else { return }
            if elapsed >= 0.5, bytes > last.bytes {
                let rate = Double(bytes - last.bytes) / elapsed
                speed = speed == 0 ? rate : 0.7 * speed + 0.3 * rate
            }
        }
        sample = (now, bytes)
        let size = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        var detail = "\(size(bytes)) / \(size(downloadSize))"
        if speed >= 1, bytes < downloadSize {
            let seconds = ceil(Double(downloadSize - bytes) / speed)
            detail += " · " + size(Int64(speed.rounded())) + text("/s", "/с")
            detail += text(" · ETA ≈ ", " · Осталось ≈ ") + Self.remainingTime(seconds)
        }
        transferDetail = detail
    }

    static func remainingTime(_ seconds: Double) -> String {
        if seconds < 60 { return seconds.rounded(.up).formatted() + text(" s", " с") }
        let minutes = Int(ceil(seconds / 60))
        let hours = minutes / 60
        let rest = minutes % 60
        let hourText = hours > 0 ? "\(hours)" + text(" h", " ч") : ""
        let minuteText = rest > 0 ? "\(rest)" + text(" min", " мин") : ""
        return [hourText, minuteText].filter { !$0.isEmpty }.joined(separator: " ")
    }
    @Published private(set) var preparingRuntime = false
    @Published private(set) var downloadError = ""
    private var transfer: Task<Void, Never>?
    private var pause: InklingSource.Pause?
    private var transferID = UUID()

    @Published private(set) var downloadName = ""
    private struct SuspendedDownload {
        let root: URL
        let variant: GGUFVariant?
        let bundle: MLXBundle?
        let selection: UUID
        let recommended: Bool
        let mirai: Bool
        var assets: [InklingSource.Asset] {
            mirai ? Mirai.assets : (bundle?.assets ?? variant.map { [$0.asset] } ?? InklingSource.assets)
        }
    }
    @Published private var suspended: SuspendedDownload?
    // Keep a public, revision-pinned Hub selector, never request URLs or auth data.
    // Re-fetch and validate the manifest on explicit user action before resuming.
    private func bookmarkKey(_ root: URL) -> String {
        "pausedModel." + Data(SHA256.hash(data: Data(root.standardizedFileURL.path.utf8))).base64EncodedString()
    }
    var pendingSource: HubSelection? {
        guard let root, transfer == nil, suspended == nil,
              let link = UserDefaults.standard.string(forKey: bookmarkKey(root)),
              let choice = HubSelection(link: link), choice.revision != nil else { return nil }
        return choice
    }
    func forgetSource() {
        guard let root, transfer == nil else { return }
        UserDefaults.standard.removeObject(forKey: bookmarkKey(root))
        objectWillChange.send()
    }
    var hasPausedTransfer: Bool {
        guard let suspended else { return false }
        return suspended.root == root && transfer == nil
    }
    var resumableDownload: Int64? {
        guard hasPausedTransfer, let suspended else { return nil }
        return savedBytes(suspended.assets)
    }

    func resumeDownload() {
        guard let suspended, suspended.root == root else { return }
        download(suspended.variant, bundle: suspended.bundle, recommended: suspended.recommended,
                 originalSelection: suspended.selection, mirai: suspended.mirai)
    }

    func discardDownload() {
        guard let suspended, suspended.root == root, transfer == nil else { return }
        discardPartial(suspended.assets)
    }

    private enum Installed { case gguf(String), folder(String) }
    @Published private var installed: Installed?
    var installedTitle: String? {
        switch installed {
        case .gguf(let id): return ggufs.first { $0.id == id }?.title
        case .folder(let name): return models.first { $0.name == name && $0.missing.isEmpty }?.name
        case nil: return nil
        }
    }

    func openInstalled() {
        guard !busy, transfer == nil, installedTitle != nil else { return }
        switch installed {
        case .gguf(let id):
            guard let file = ggufs.first(where: { $0.id == id }) else { return }
            selectGGUF(file)
        case .folder(let name): select(name)
        case nil: return
        }
        installed = nil
        libraryOpen = false
    }

    private(set) var downloadSize = InklingSource.total
    func installRecommended(_ variant: GGUFVariant) {
        guard SmartSelect.candidates.contains(where: {
            $0.repo == variant.repo && $0.revision == variant.revision && $0.path == variant.path &&
            $0.asset.name == variant.asset.name && $0.asset.hash == variant.asset.hash && $0.asset.size == variant.asset.size
        }) else { return }
        download(variant, recommended: true)
    }

    weak var chatRuntime: Runtime?

    func download(_ variant: GGUFVariant? = nil, bundle: MLXBundle? = nil, recommended: Bool = false,
                  originalSelection: UUID? = nil, mirai: Bool = false) {
        guard let root, transfer == nil, !busy else { return }
        guard !mirai || (Mirai.worker != nil && variant == nil && bundle == nil) else { return }
        let selectionAtStart = originalSelection ?? selectionID
        let id = UUID()
        transferID = id
        let key = bookmarkKey(root)
        if !recommended {
            if let variant {
                let path = variant.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
                if let path {
                    UserDefaults.standard.set("https://huggingface.co/\(variant.repo)/blob/\(variant.revision)/\(path)", forKey: key)
                }
            } else if let bundle {
                UserDefaults.standard.set("https://huggingface.co/\(bundle.repo)/tree/\(bundle.revision)", forKey: key)
            }
        }
        suspended = nil
        installed = nil
        downloadName = mirai ? Mirai.standard : (bundle?.repo ?? variant?.asset.name ?? InklingSource.folder)
        completedDownload = nil
        downloadSize = mirai ? Mirai.total : (bundle?.total ?? variant?.asset.size ?? InklingSource.total)
        preparingRuntime = variant != nil
        transferDetail = ""
        sample = nil
        speed = 0
        progress = 0
        downloadError = ""
        let intent = InklingSource.Pause()
        pause = intent
        transfer = Task(priority: .utility) {
            var ready = false
            var finished = false
            defer {
                if !recommended && (variant != nil || bundle != nil) &&
                    (finished || (Task.isCancelled && !intent.requested)) {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                transfer = nil
                pause = nil
                preparingRuntime = false
                progress = nil
                transferDetail = ""
                if ready, selectionAtStart == selectionID, self.root == root,
                   chatRuntime?.child == nil, chatRuntime?.asking != true, chatRuntime?.pendingQuestion == nil,
                   transferID == id, !Task.isCancelled, !intent.requested {
                    openInstalled()
                }
            }
            do {
                if let variant {
                    // A library download targets the exact Hub revision, even if a
                    // different repository uses the same filename.
                    let match = recommended ? SmartSelect.downloadMatch(variant, root: root, installed: ggufs).local : .absent
                    if match == .conflict {
                        downloadError = text("File conflict. Choose manually.", "Конфликт файлов. Выберите вручную.")
                        return
                    }
                    if let fileID = match.fileID {
                        guard let file = ggufs.first(where: { $0.id == fileID }) else { return }
                        preparingRuntime = false
                        progress = 1
                        try await Self.verifyExisting(file.file, asset: variant.asset)
                        try Task.checkCancellation()
                        guard self.root == root, transferID == id, !busy else { return }
                        preparingRuntime = true
                    }
                    try await StarterRuntime.prepare()
                    try Task.checkCancellation()
                    guard self.root == root, transferID == id, !busy else { return }
                    preparingRuntime = false
                    if let fileID = match.fileID {
                        installed = .gguf(fileID)
                        ready = true
                        return
                    }
                }
                try await InklingSource.install(at: root, variant: variant, bundle: bundle, mirai: mirai, pause: intent) { value in
                    let now = ProcessInfo.processInfo.systemUptime
                    Task { @MainActor in
                        guard self.transferID == id else { return }
                        self.report(value, at: now)
                    }
                }
                if self.root == root {
                    if let variant {
                        let file = root.appendingPathComponent(variant.folder).appendingPathComponent(variant.asset.name)
                        let model = try GGUFModel.inspect(file)
                        ggufs.removeAll { $0.id == model.id }
                        ggufs.insert(model, at: 0)
                        installed = .gguf(model.id)
                        ready = true
                    } else if mirai {
                        models.removeAll { $0.name == Mirai.standard }
                        models.insert(ModelFolder(name: Mirai.standard, missing: [], mlx: false), at: 0)
                        installed = .folder(Mirai.standard)
                        ready = true
                    } else {
                        installed = .folder(bundle?.folder ?? InklingSource.folder)
                        refresh()
                    }
                    finished = true
                    if !Task.isCancelled { completedDownload = downloadName }
                }
            } catch {
                guard self.root == root else { return }
                if intent.requested || (!Task.isCancelled && error is URLError) {
                    suspended = SuspendedDownload(root: root, variant: variant, bundle: bundle,
                                                  selection: selectionAtStart, recommended: recommended, mirai: mirai)
                }
                if !Task.isCancelled {
                    downloadError = error.localizedDescription
                }
            }
        }
    }
    nonisolated static func verifyExisting(_ file: URL, asset: InklingSource.Asset) async throws {
        guard file.resolvingSymlinksInPath().standardizedFileURL == file.standardizedFileURL,
              try GGUFModel.inspect(file).size == asset.size else { throw InklingSource.Failure.integrity }
        try asset.verify(file)
    }

    func cancelDownload() { transfer?.cancel() }

    func pauseDownload() {
        guard let transfer, !transfer.isCancelled else { return }
        pause?.request()
        transfer.cancel()
    }

    func savedBytes(_ assets: [InklingSource.Asset]) -> Int64 {
        guard let root, transfer == nil else { return 0 }
        return assets.filter(\.resumable).reduce(0) { total, asset in
            total + ((try? WeightTransfer.saved(WeightTransfer.path(root, asset), size: asset.size)) ?? 0)
        }
    }

    func discardPartial(_ assets: [InklingSource.Asset]) {
        guard let root, transfer == nil else { return }
        do {
            for asset in assets where asset.resumable {
                try WeightTransfer.discard(root, asset: asset)
            }
            if suspended?.assets.map(\.hash) == assets.map(\.hash) {
                if suspended?.recommended == false && (suspended?.variant != nil || suspended?.bundle != nil) {
                    forgetSource()
                }
                suspended = nil
            }
            downloadError = ""
        } catch { downloadError = error.localizedDescription }
    }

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

    func refresh(directory: URL? = nil, opening: (item: ModelImport, runtime: Runtime)? = nil) {
        refresh(using: ModelCLI(directory: directory ?? root), explicit: directory != nil, opening: opening)
    }

    @discardableResult
    func refresh(using cli: some ModelListing, explicit: Bool,
                 opening: (item: ModelImport, runtime: Runtime)? = nil) -> Task<Void, Never>? {
        guard !fermionSelected, opening?.item.neutrino == nil else { return nil }
        guard !explicit || transfer == nil else { return nil }
        let previousRoot = root?.standardizedFileURL.path
        let previous = selection
        let previousFile = gguf?.id
        let server = serverMode
        let priorSelection = selectionID
        let requested = opening?.item
        revision += 1
        let id = revision
        busy = true
        message = nil
        func clearSelection() {
            inspection = nil
            models = []
            gguf = nil
            ggufs = []
            indexed = []
            hasAdapter = false
            selectionID = UUID()
            selection = nil
            serverMode = false
        }
        // A directory chosen in the picker can disappear before the scan
        // completes. Commit the new root and its selection together.
        if !explicit && opening == nil { clearSelection() }
        return Task {
            do {
                let path = try await cli.root()
                guard id == revision else { return }
                if !explicit && opening == nil { root = path }
                let (entries, adapter, files, bundles) = try await Task.detached(priority: .utility) {
                    // Keep the original directory alive so its inode cannot be reused
                    // while the CLI and the GGUF scanner resolve the selected path.
                    let directory = explicit ? Darwin.open(path.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1
                    guard !explicit || directory >= 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    defer { if directory >= 0 { close(directory) } }
                    let dir = path.appendingPathComponent("Inkling-2-Mini-Uncensored-LoRA")
                    let found = ["adapter_model.safetensors", "adapter_config.json"].allSatisfy {
                        FileManager.default.isReadableFile(atPath: dir.appendingPathComponent($0).path)
                    }
                    // A clean Mac may not have a Models directory yet. Create it
                    // only after an explicit download, not while showing the picker.
                    let entries: [ModelFolder]
                    do {
                        guard try path.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                            throw POSIXError(.ENOTDIR)
                        }
                        entries = try await cli.list()
                    } catch let error as CocoaError where !explicit &&
                        (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile) {
                        entries = []
                    }
                    let bundles = entries.filter { $0.missing.isEmpty && $0.mlx == true }.map(\.name)
                    let files = GGUFModel.scan(path)
                    if let requested {
                        let current = try await ModelImport.inspect(requested.url)
                        guard current.size == requested.size, current.format == requested.format,
                              current.gguf?.stamp == requested.gguf?.stamp,
                              current.gguf?.layout == requested.gguf?.layout,
                              current.gguf?.museGlimmer == requested.gguf?.museGlimmer else {
                            throw InklingSource.Failure.integrity
                        }
                        if let file = current.gguf {
                            guard files.contains(where: { $0.id == file.id && $0.stamp == file.stamp && $0.layout == file.layout })
                            else { throw InklingSource.Failure.integrity }
                        } else {
                            guard path.standardizedFileURL.path == current.url.deletingLastPathComponent().path,
                                  entries.contains(where: { $0.name == current.url.lastPathComponent && $0.missing.isEmpty })
                            else { throw InklingSource.Failure.integrity }
                        }
                    }
                    if explicit {
                        var original = stat(), current = stat()
                        guard fstat(directory, &original) == 0,
                              fstatat(AT_FDCWD, path.path, &current, 0) == 0,
                              original.st_dev == current.st_dev, original.st_ino == current.st_ino else {
                            throw CocoaError(.fileReadNoSuchFile)
                        }
                    }
                    return (entries, found, files, bundles)
                }.value
                guard id == revision else { return }
                if let opening {
                    let runtime = opening.runtime
                    guard priorSelection == selectionID, runtime.child == nil, runtime.local == nil,
                          !runtime.asking, runtime.pendingQuestion == nil, progress == nil, !hasPausedTransfer, pendingSource == nil else {
                        busy = false
                        message = text("Selection changed or session busy. Try again.", "Выбор изменился или сессия занята. Повторите попытку.")
                        return
                    }
                }
                if explicit || opening != nil {
                    if root != path {
                        installed = nil
                        suspended = nil
                        completedDownload = nil
                        downloadError = ""
                    }
                    if opening == nil { clearSelection() }
                    root = path
                }
                hasAdapter = adapter
                models = entries
                ggufs = files
                indexed = bundles
                busy = false
                let sameRoot = previousRoot == path.standardizedFileURL.path
                if transfer == nil, suspended == nil, pendingSource == nil, Mirai.worker != nil,
                   !entries.contains(where: { $0.name == Mirai.standard }), savedBytes(Mirai.assets) > 0 {
                    downloadName = Mirai.standard
                    downloadSize = Mirai.total
                    suspended = SuspendedDownload(root: path, variant: nil, bundle: nil,
                                                  selection: selectionID, recommended: false, mirai: true)
                }
                if transfer == nil, suspended == nil, pendingSource == nil, let variant = SmartSelect.candidates.first(where: {
                    $0.installed(in: files) == nil && savedBytes([$0.asset]) > 0
                }) {
                    downloadName = variant.asset.name
                    downloadSize = variant.asset.size
                    suspended = SuspendedDownload(root: path, variant: variant, bundle: nil,
                                                  selection: selectionID, recommended: true, mirai: false)
                }
                if let requested {
                    if let file = requested.gguf { selectGGUF(file) }
                    else { select(requested.url.lastPathComponent) }
                    return
                }
                if sameRoot, let previous = files.first(where: { $0.id == previousFile }) {
                    selectGGUF(previous, remember: false)
                    return
                }
                if sameRoot, let previous, previousFile == nil,
                   entries.contains(where: { $0.name == previous && $0.missing.isEmpty }) {
                    select(previous, server: server, remember: false)
                    return
                }
                switch lastModel.restore(root: path, files: files, entries: entries) {
                case .gguf(let id):
                    if let file = files.first(where: { $0.id == id }) { selectGGUF(file, remember: false) }
                case .folder(let name, let server):
                    select(name, server: server, remember: false)
                case nil:
                    if previous != nil {
                        message = text("Choose a model in this folder.", "Выберите модель в этом каталоге.")
                        return
                    }
                    if let preferred = entries.first(where: { $0.name == Runtime.models[0] && $0.missing.isEmpty }) {
                        select(preferred.name, remember: false)
                    } else if let file = files.first {
                        selectGGUF(file, remember: false)
                    } else if let entry = entries.first(where: { $0.missing.isEmpty }) ?? entries.first {
                        select(entry.name, remember: false)
                    }
                }
            } catch {
                guard id == revision else { return }
                message = opening == nil ? error.localizedDescription :
                    text("Could not verify the model. The previous selection was kept.",
                         "Не удалось проверить модель. Прежний выбор сохранён.")
                busy = false
            }
        }
    }

    func select(_ name: String, server: Bool = false, remember: Bool = true) {
        guard !fermionSelected, let entry = models.first(where: { $0.name == name }) else { return }
        if remember { optimized = false }
        gguf = nil
        revision += 1
        let id = revision
        selectionID = UUID()
        serverMode = indexed.contains(name) || Mirai.names.contains(name) || (server && name == Runtime.models[0])
        selection = name
        inspection = nil
        message = nil
        busy = entry.missing.isEmpty
        guard busy else { return }
        if remember, let root {
            lastModel.remember(root.appendingPathComponent(name), mode: serverMode ? "server" : "local")
        }
        let cli = ModelCLI(directory: root)
        Task {
            do {
                let result = try await cli.inspect(name)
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

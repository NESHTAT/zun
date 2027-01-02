import Foundation
import Darwin

struct GGUFModel: Identifiable {
    let file: URL
    let size: Int64
    var id: String { file.path }
    var title: String {
        if daily { return "Qwen3.5 9B · Uncensored · Vision" }
        if museGlimmer && file.lastPathComponent == Self.museRelease.path && size == Self.museRelease.asset.size {
            return Self.museTitle
        }
        return file.deletingPathExtension().lastPathComponent
    }
    static let museTitle = "Muse Glimmer 1.5 · 30B · Q4_K"
    static let museRelease: GGUFVariant = {
        let name = "Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"
        return GGUFVariant(repo: "meta-models/Muse-Glimmer-1.5-30B-GGUF",
                           revision: "916bf4e6737f6e99751310a7d4c569f21da516aa", path: name,
                           asset: .init(name: name, size: 15_686_273_440,
                                        hash: "ded20b3bb3e98b9872a53e6e4c59b4b2e4c77d793c9559ac5c534d415addeb91"))
    }()
    let museGlimmer: Bool
    static let dailyName = "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive"
    private static let projectorSize: Int64 = 921_704_448
    var daily: Bool { file.lastPathComponent == Self.dailyName + "-Q4_K_M.gguf" && size == 5_627_044_224 }
    var projector: URL { file.deletingLastPathComponent().appendingPathComponent("mmproj-" + Self.dailyName + "-BF16.gguf") }
    var context: Int { daily ? 8192 : 4096 }

    struct ContextLayout: Equatable {
        let maximum: Int
        let bytesPerToken: Int64
        let q8Compatible: Bool
    }
    let layout: ContextLayout?
    struct SelectionStamp: Equatable {
        let weights: ModelFileStamp
        let projector: ModelFileStamp?
    }
    private(set) var stamp: SelectionStamp?
    init(file: URL, size: Int64, museGlimmer: Bool, layout: ContextLayout? = nil) {
        self.file = file
        self.size = size
        self.museGlimmer = museGlimmer
        self.layout = layout
    }
    var contexts: [Int] {
        if daily { return [8192] }
        return [4096, 8192, 16384, 32768].filter { $0 <= (layout?.maximum ?? 4096) }
    }
    enum Cache: Int, CaseIterable {
        case off = 0, small = 256, medium = 512, large = 1024
        var bytes: Int64 { Int64(rawValue) << 20 }
    }
    struct Options {
        var context: Int? = 4096 // nil means automatic
        var cache: Cache? = .off // nil: use only spare RAM after choosing context
        var q8KV = false
    }

    var supportsQ8KV: Bool { !daily && !museGlimmer && layout?.q8Compatible == true }

    // Tensor payload only. Keep the FP16 launch budget until measured on hardware.
    func kvPayload(context: Int, q8: Bool) -> Int64? {
        guard let layout, contexts.contains(context), !q8 || supportsQ8KV else { return nil }
        let fp16 = layout.bytesPerToken * Int64(context)
        // Q8_0 stores 32 signed bytes and one FP16 scale per block.
        return q8 ? (fp16 / 64) * 34 : fp16
    }
    func resolve(_ options: Options, available: Int64?) -> Int {
        if daily { return 8192 }
        if let fixed = options.context { return fixed }
        guard let available else { return 4096 }
        // Grow beyond the baseline only with an extra GiB of breathing room.
        return contexts.last { budget(context: $0) + (options.cache?.bytes ?? 0) + gib <= available } ?? 4096
    }

    func allocation(_ options: Options, available: Int64?) -> (tokens: Int, cache: Cache) {
        let tokens = resolve(options, available: available)
        if let fixed = options.cache { return (tokens, fixed) }
        guard let available, available > 0, contexts.contains(tokens) else { return (tokens, .off) }
        let spare = available - budget(context: tokens) - gib
        return (tokens, Cache.allCases.last { $0.bytes <= spare } ?? .off)
    }

    // Keep the largest possible part of the selected cache while restoring the
    // window available without it. Never shorten a manually selected context.
    func cacheSuggestion(_ options: Options, available: Int64?) -> (cache: Cache, tokens: Int)? {
        guard let selected = options.cache, selected != .off, let available else { return nil }
        let target = resolve(Options(context: options.context), available: available)
        let current = resolve(options, available: available)
        guard contexts.contains(target), budget(context: target) <= available,
              current < target || budget(context: current) + selected.bytes > available else { return nil }
        for cache in Cache.allCases.reversed() where cache.rawValue < selected.rawValue {
            let candidate = Options(context: options.context, cache: cache)
            if resolve(candidate, available: available) == target,
               budget(context: target) + cache.bytes <= available {
                return (cache, target)
            }
        }
        return nil
    }
    func budget(context: Int) -> Int64 {
        // The baseline already budgets for 4K. Charge only extra FP16 K/V rows.
        Self.budget(size) + (daily ? Self.projectorSize : 0) + Int64(context - 4096) * (layout?.bytesPerToken ?? 0)
    }
    // Probe only the small leading metadata. Do not scan tokenizer strings or
    // allocate using file-supplied lengths. Unknown layouts keep generic GGUF defaults.
    private static func metadata(_ data: Data) -> (muse: Bool, layout: ContextLayout?) {
        var cursor = 16
        func take(_ count: Int) -> Data? {
            guard count <= data.count - cursor else { return nil }
            defer { cursor += count }
            return data[cursor..<(cursor + count)]
        }
        func number(_ width: Int) -> UInt64? {
            take(width)?.reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        func string() -> Data? {
            guard let length = number(8), length <= 4096 else { return nil }
            return take(Int(length))
        }
        let unknown: (Bool, ContextLayout?) = (false, nil)
        guard let fields = number(8) else { return unknown }
        var architecture: String?
        var values = [String: Int]()
        for _ in 0..<min(fields, 128) {
            guard let raw = string(), let type = number(4) else { return unknown }
            let key = String(decoding: raw, as: UTF8.self)
            switch key {
            case "general.architecture":
                guard architecture == nil, type == 8, let value = string() else { return unknown }
                architecture = String(decoding: value, as: UTF8.self)
            case "muse-glimmer.block_count", "muse-glimmer.embedding_length", "qwen3.context_length",
                 "qwen3.block_count", "qwen3.attention.head_count_kv",
                 "qwen3.attention.key_length", "qwen3.attention.value_length":
                guard values[key] == nil, type == 4, let n = number(4) else { return unknown }
                values[key] = Int(n)
            default:
                if type == 9 {
                    // Some exporters place short arrays of tags before architecture metadata.
                    guard number(4) == 8, let count = number(8), count <= 128 else { return unknown }
                    for _ in 0..<count { guard string() != nil else { return unknown } }
                } else if type == 8 {
                    guard string() != nil else { return unknown }
                } else {
                    let sizes = [1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8]
                    guard type < sizes.count, take(sizes[Int(type)]) != nil else { return unknown }
                }
            }
            if architecture == "muse-glimmer", values["muse-glimmer.block_count"] == 52,
               values["muse-glimmer.embedding_length"] == 6656 { return (true, nil) }
            if architecture == "qwen3", let maximum = values["qwen3.context_length"], (8192...1_048_576).contains(maximum),
               let layers = values["qwen3.block_count"], (1...256).contains(layers),
               let heads = values["qwen3.attention.head_count_kv"], (1...128).contains(heads),
               let k = values["qwen3.attention.key_length"], (1...512).contains(k),
               let v = values["qwen3.attention.value_length"], (1...512).contains(v) {
                return (false, ContextLayout(maximum: maximum, bytesPerToken: Int64(2 * layers * heads * (k + v)),
                                             q8Compatible: k == 128 && v == 128))
            }
        }
        return unknown
    }
    static var executable: URL? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ZUN Studio/Runtime/llama-b13521/llama-server")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static func candidate(_ name: String) -> Bool {
        let lower = name.lowercased()
        let base = lower.split(separator: "/").last ?? ""
        return lower.hasSuffix(".gguf") && !base.hasPrefix("dflash-") &&
            !lower.contains("mmproj") && !lower.contains("imatrix") &&
            lower.range(of: #"-\d+-of-\d+\.gguf$"#, options: .regularExpression) == nil
    }

    static func portAvailable(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint in
                let length = socklen_t(MemoryLayout<sockaddr_in>.size)
                if Darwin.bind(fd, endpoint, length) == 0 { return true }
                // A just-stopped server can leave TIME_WAIT sockets behind.
                // On macOS SO_REUSEADDR alone can overlap a wildcard listener.
                guard errno == EADDRINUSE else { return false }
                guard connectionRefused(endpoint, length) else { return false }
                var reuse: Int32 = 1
                return setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 &&
                    Darwin.bind(fd, endpoint, length) == 0
            }
        }
    }

    private static func connectionRefused(_ endpoint: UnsafePointer<sockaddr>, _ length: socklen_t) -> Bool {
        let probe = socket(AF_INET, SOCK_STREAM, 0)
        guard probe >= 0 else { return false }
        defer { close(probe) }
        guard fcntl(probe, F_SETFL, O_NONBLOCK) == 0 else { return false }
        if Darwin.connect(probe, endpoint, length) == 0 { return false }
        if errno == ECONNREFUSED { return true }
        guard errno == EINPROGRESS else { return false }
        var event = pollfd(fd: probe, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&event, 1, 50) == 1 else { return false }
        var result: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(probe, SOL_SOCKET, SO_ERROR, &result, &size) == 0 && result == ECONNREFUSED
    }

    static func inspect(_ file: URL) throws -> Self {
        var named = stat()
        guard candidate(file.lastPathComponent), lstat(file.path, &named) == 0,
              named.st_mode & S_IFMT == S_IFREG, named.st_size >= 24, named.st_size <= 1 << 40
        else { throw InklingSource.Failure.integrity }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw InklingSource.Failure.integrity }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let stamp = try ModelFileStamp(descriptor: fd)
        guard stamp.device == named.st_dev, stamp.inode == named.st_ino, stamp.size == named.st_size,
              let header = try handle.read(upToCount: 16 << 10), header.count >= 24,
              header.starts(with: [71, 71, 85, 70]), [2, 3].contains(header[4]),
              header[5..<8].allSatisfy({ $0 == 0 }), header[8..<16].contains(where: { $0 != 0 })
        else { throw InklingSource.Failure.integrity }
        let info = metadata(header)
        guard try ModelFileStamp(descriptor: fd) == stamp else { throw InklingSource.Failure.integrity }
        var model = Self(file: file, size: stamp.size, museGlimmer: info.muse, layout: info.layout)
        // Keep incomplete pairs visible in the catalog, but never admit them to launch.
        let companion = model.daily ? try? ModelFileStamp(model.projector.standardizedFileURL) : nil
        model.stamp = SelectionStamp(weights: stamp, projector: companion)
        return model
    }

    static func scan(_ root: URL) -> [Self] {
        func files(_ dir: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [
                .isDirectoryKey, .isSymbolicLinkKey
            ], options: .skipsHiddenFiles)) ?? []
        }
        let top = files(root)
        let sub = top.filter {
            let m = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return m?.isDirectory == true && m?.isSymbolicLink == false
        }
        return (top + sub.flatMap(files)).filter { candidate($0.lastPathComponent) }
            .compactMap { try? inspect($0) }.sorted { $0.title < $1.title }
    }

    func validate() throws {
        guard let stamp, file.resolvingSymlinksInPath().standardizedFileURL == file.standardizedFileURL,
              case let current = try Self.inspect(file), current.size == size,
              current.stamp == stamp, current.museGlimmer == museGlimmer, current.layout == layout
        else { throw InklingSource.Failure.integrity }
        if daily {
            guard stamp.projector?.size == Self.projectorSize,
                  projector.resolvingSymlinksInPath().standardizedFileURL == projector.standardizedFileURL
            else { throw InklingSource.Failure.integrity }
        }
    }

    func preflight(_ options: Options) throws -> (context: Int, cache: Cache, plan: ServerPlan) {
        try validate()
        guard let available = estimatedFreeRAM() else { throw InferenceGuard.Failure.memory }
        let (tokens, cache) = allocation(options, available: available)
        guard contexts.contains(tokens), !options.q8KV || supportsQ8KV else { throw InklingSource.Failure.integrity }
        return (tokens, cache, estimate(available: available, context: tokens, cache: cache))
    }

    static func budget(_ size: Int64) -> Int64 { size + 5 * gib }

    func estimate(available: Int64, context: Int? = nil, cache: Cache = .off) -> ServerPlan {
        let context = context ?? self.context
        let required = budget(context: context) + cache.bytes
        let ok = available >= required
        return ServerPlan(status: ok ? "PREFLIGHT_OK" : "BLOCKED", model: id, server: nil,
                          memory_estimate: .init(estimated_available_gib: Double(available) / Double(gib),
                             scenarios: [.init(context: context, budget_gib: Double(required) / Double(gib),
                                              margin_gib: Double(available - required) / Double(gib))]),
                          problems: [])
    }

    func arguments(alias: String, mode: SmartSelect.Mode = .balance, context: Int? = nil, cache: Cache = .off,
                   q8KV: Bool = false) -> [String] {
        let context = context ?? self.context
        let active = mode.resolved
        let threads = active == .eco ? "1" : "2"
        var args = ["--model", file.path, "--alias", alias, "--host", "127.0.0.1", "--port", "8003",
         "--offline", "--no-webui", "--no-agent", "--no-slots", "--api-key-file", "/dev/stdin", "--no-warmup", "--parallel", "1",
         "--ctx-size", String(context), "--threads", threads, "--threads-batch", threads, "--batch-size", "128",
         "--ubatch-size", active == .eco ? "32" : active == .performance ? "128" : "64", "--cache-ram", String(cache.rawValue)]
        if q8KV && supportsQ8KV {
            args += ["--flash-attn", "on", "--cache-type-k", "q8_0", "--cache-type-v", "q8_0"]
        }
        if daily || active != .performance {
            args += ["--poll", "0", "--poll-batch", "0"]
        }
        if daily {
            args += ["--mmproj", projector.path, "--image-max-tokens", "1024",
                     "--chat-template-kwargs", #"{"enable_thinking":false}"#, "--sleep-idle-seconds", "300"]
        }
        return args
    }
}

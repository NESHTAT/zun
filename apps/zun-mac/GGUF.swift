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
    var daily: Bool { file.lastPathComponent == Self.dailyName + "-Q4_K_M.gguf" && size == 5_627_044_224 }
    var projector: URL { file.deletingLastPathComponent().appendingPathComponent("mmproj-" + Self.dailyName + "-BF16.gguf") }
    var context: Int { daily ? 8192 : 4096 }

    // Probe only the small leading metadata. Do not scan tokenizer strings or
    // allocate using file-supplied lengths. Unknown layouts keep generic GGUF defaults.
    private static func museText(_ data: Data) -> Bool {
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
        guard let fields = number(8) else { return false }
        var architecture = false, layers = false, width = false
        for _ in 0..<min(fields, 128) {
            guard let key = string(), let type = number(4) else { return false }
            switch String(decoding: key, as: UTF8.self) {
            case "general.architecture":
                guard type == 8, string() == Data("muse-glimmer".utf8) else { return false }
                architecture = true
            case "muse-glimmer.block_count":
                guard type == 4, number(4) == 52 else { return false }
                layers = true
            case "muse-glimmer.embedding_length":
                guard type == 4, number(4) == 6656 else { return false }
                width = true
            default:
                if type == 8 {
                    guard string() != nil else { return false }
                } else {
                    let sizes = [1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8]
                    guard type < sizes.count, type != 9, take(sizes[Int(type)]) != nil else { return false }
                }
            }
            if architecture && layers && width { return true }
        }
        return false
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
        let meta = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard candidate(file.lastPathComponent), meta.isRegularFile == true, meta.isSymbolicLink != true,
              let size = meta.fileSize, size >= 24, size <= 1 << 40 else { throw InklingSource.Failure.integrity }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 16 << 10), header.count >= 24,
              header.starts(with: [71, 71, 85, 70]), [2, 3].contains(header[4]),
              header[5..<8].allSatisfy({ $0 == 0 }), header[8..<16].contains(where: { $0 != 0 })
        else { throw InklingSource.Failure.integrity }
        return Self(file: file, size: Int64(size), museGlimmer: museText(header))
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

    func plan() throws -> ServerPlan {
        guard file.resolvingSymlinksInPath().standardizedFileURL == file.standardizedFileURL,
              case let current = try Self.inspect(file), current.size == size,
              current.museGlimmer == museGlimmer, let available = estimatedFreeRAM()
        else { throw InklingSource.Failure.integrity }
        if daily {
            let meta = try projector.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink != true, meta.fileSize == 921_704_448,
                  projector.resolvingSymlinksInPath().standardizedFileURL == projector.standardizedFileURL
            else { throw InklingSource.Failure.integrity }
        }
        return estimate(available: available)
    }

    static func budget(_ size: Int64) -> Int64 { size + 5 * gib }

    func estimate(available: Int64) -> ServerPlan {
        // Planning heuristic, not a model-specific KV allocation.
        let required = Self.budget(size) + (daily ? 921_704_448 : 0)
        let ok = available >= required
        return ServerPlan(status: ok ? "PREFLIGHT_OK" : "BLOCKED", model: id, server: nil,
                          memory_estimate: .init(estimated_available_gib: Double(available) / Double(gib),
                             scenarios: [.init(context: context, budget_gib: Double(required) / Double(gib),
                                              margin_gib: Double(available - required) / Double(gib))]),
                          problems: [])
    }

    func arguments(alias: String, mode: SmartSelect.Mode = .balance) -> [String] {
        let active = mode.resolved
        let threads = active == .eco ? "1" : "2"
        var args = ["--model", file.path, "--alias", alias, "--host", "127.0.0.1", "--port", "8003",
         "--offline", "--no-webui", "--no-agent", "--no-warmup", "--parallel", "1",
         "--ctx-size", String(context), "--threads", threads, "--threads-batch", threads, "--batch-size", "128",
         "--ubatch-size", active == .eco ? "32" : active == .performance ? "128" : "64", "--cache-ram", "0"]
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

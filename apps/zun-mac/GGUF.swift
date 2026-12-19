import Foundation
import Darwin

struct GGUFModel: Identifiable {
    let file: URL
    let size: Int64
    var id: String { file.path }
    var title: String { file.deletingPathExtension().lastPathComponent }
    static var executable: URL? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ZUN Studio/Runtime/llama-b13521/llama-server")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static func candidate(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".gguf") && !lower.contains("mmproj") && !lower.contains("imatrix") &&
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
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    static func inspect(_ file: URL) throws -> Self {
        let meta = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard candidate(file.lastPathComponent), meta.isRegularFile == true, meta.isSymbolicLink != true,
              let size = meta.fileSize, size >= 24, size <= 1 << 40 else { throw InklingSource.Failure.integrity }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 24), header.count == 24,
              header.starts(with: [71, 71, 85, 70]), [2, 3].contains(header[4]),
              header[5..<8].allSatisfy({ $0 == 0 }), header[8..<16].contains(where: { $0 != 0 })
        else { throw InklingSource.Failure.integrity }
        return Self(file: file, size: Int64(size))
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
              try Self.inspect(file).size == size, let available = estimatedFreeRAM()
        else { throw InklingSource.Failure.integrity }
        // Planning heuristic, not a model-specific KV allocation.
        let required = size + 5 * gib
        let ok = available >= required
        return ServerPlan(status: ok ? "PREFLIGHT_OK" : "BLOCKED", model: id, server: nil,
                          memory_estimate: .init(estimated_available_gib: Double(available) / Double(gib),
                            scenarios: [.init(context: 4096, budget_gib: Double(required) / Double(gib),
                                              margin_gib: Double(available - required) / Double(gib))]),
                          problems: [])
    }

    func arguments(alias: String) -> [String] {
        ["--model", file.path, "--alias", alias, "--host", "127.0.0.1", "--port", "8003",
         "--offline", "--no-webui", "--no-agent", "--no-warmup", "--parallel", "1",
         "--ctx-size", "4096", "--threads", "2", "--threads-batch", "2", "--batch-size", "128",
         "--ubatch-size", "64", "--cache-ram", "0"]
    }
}

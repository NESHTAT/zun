import Foundation

struct HubModel: Identifiable, Decodable {
    struct Files: Decodable { let totalFileSize: Int64? }
    let id: String
    let downloads: Int?
    let tags: [String]?
    let safetensors: Files?
    var supported: Bool { id == "trymirai/\(InklingSource.folder)" }
    var size: Int64? {
        if supported { return InklingSource.total }
        guard let n = safetensors?.totalFileSize, n > 0 else { return nil }
        return n
    }
    var format: String {
        if supported { return "ZUN · Metal" }
        let flags = Set(tags ?? [])
        if flags.contains("gguf") { return "GGUF" }
        if flags.contains("mlx") { return "MLX" }
        if flags.contains("peft") || flags.contains("lora") { return "LoRA" }
        return flags.contains("safetensors") || safetensors != nil ? "Safetensors" : "Hugging Face"
    }
    var link: URL? {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.count <= 96 &&
                $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }) else { return nil }
        return URL(string: "https://huggingface.co/\(id)")
    }
}

enum ModelSearch {
    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static func find(_ name: String, gguf: Bool = false) async throws -> [HubModel] {
        var url = URLComponents(string: "https://huggingface.co/api/models")!
        url.queryItems = [
            URLQueryItem(name: "search", value: name), URLQueryItem(name: "limit", value: "30"),
            URLQueryItem(name: "sort", value: "downloads"), URLQueryItem(name: "direction", value: "-1")
        ] + ["downloads", "safetensors", "tags"].map { URLQueryItem(name: "expand", value: $0) }
        if gguf { url.queryItems?.append(URLQueryItem(name: "filter", value: "gguf")) }
        guard let endpoint = url.url else { throw URLError(.badURL) }
        let data = try await fetch(endpoint)
        var seen = Set<String>()
        let matches = try JSONDecoder().decode([HubModel].self, from: data)
            .filter { $0.link != nil && seen.insert($0.id).inserted }
        return matches.filter(\.supported) + matches.filter { !$0.supported }
    }

    static func fetch(_ endpoint: URL) async throws -> Data {
        for attempt in 0..<2 {
            do { return try await request(endpoint) }
            catch let error as URLError where [.secureConnectionFailed, .timedOut, .networkConnectionLost,
                                                .cannotConnectToHost].contains(error.code) {
                try await Task.sleep(for: .milliseconds(500 << attempt))
            }
        }
        return try await request(endpoint)
    }

    private static func request(_ endpoint: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: endpoint)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4 << 20 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
}

struct GGUFVariant: Identifiable {
    let repo, revision, path: String
    let asset: InklingSource.Asset
    var id: String { path }
    var folder: String { "GGUF-" + asset.hash }

    private struct Manifest: Decodable {
        struct File: Decodable {
            struct LFS: Decodable { let sha256: String; let size: Int64 }
            let rfilename: String
            let size: Int64?
            let lfs: LFS?
        }
        let sha: String
        let siblings: [File]
    }

    static func list(_ model: HubModel) async throws -> [Self] {
        guard model.link != nil,
              let url = URL(string: "https://huggingface.co/api/models/\(model.id)?blobs=true")
        else { throw URLError(.badURL) }
        return try await parse(ModelSearch.fetch(url), repo: model.id)
    }

    static func parse(_ data: Data, repo: String) throws -> [Self] {
        let info = try JSONDecoder().decode(Manifest.self, from: data)
        guard info.sha.count == 40, info.sha.allSatisfy(\.isHexDigit) else { throw URLError(.badServerResponse) }
        var seen = Set<String>()
        return info.siblings.compactMap { file -> Self? in
            let path = file.rfilename
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard let name = parts.last, path.count <= 512,
                  parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0.count <= 240 &&
                      $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_. +".contains($0)) } }),
                  GGUFModel.candidate(String(name)), let lfs = file.lfs, lfs.size == file.size,
                  (24...(1 << 40)).contains(lfs.size), lfs.sha256.count == 64,
                  lfs.sha256.allSatisfy(\.isHexDigit), seen.insert(path).inserted else { return nil }
            return Self(repo: repo, revision: info.sha, path: path,
                        asset: .init(name: String(name), size: lfs.size, hash: lfs.sha256.lowercased()))
        }.sorted { $0.asset.size < $1.asset.size }
    }
}

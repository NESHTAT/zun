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

    static func find(_ name: String) async throws -> [HubModel] {
        var url = URLComponents(string: "https://huggingface.co/api/models")!
        url.queryItems = [
            URLQueryItem(name: "search", value: name), URLQueryItem(name: "limit", value: "30"),
            URLQueryItem(name: "sort", value: "downloads"), URLQueryItem(name: "direction", value: "-1")
        ] + ["downloads", "safetensors", "tags"].map { URLQueryItem(name: "expand", value: $0) }
        guard let endpoint = url.url else { throw URLError(.badURL) }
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
            guard data.count < 1 << 20 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        var seen = Set<String>()
        let matches = try JSONDecoder().decode([HubModel].self, from: data)
            .filter { $0.link != nil && seen.insert($0.id).inserted }
        return matches.filter(\.supported) + matches.filter { !$0.supported }
    }
}

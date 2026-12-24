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

// Use a Hub URL only as a selector. Requests are rebuilt against the fixed
// public API; query strings, fragments and download credentials stay local.
struct HubSelection {
    let model: HubModel
    let revision: String?
    let file: String?

    init(_ model: HubModel, file: String? = nil) {
        self.model = model
        revision = nil
        self.file = file
    }

    init?(link: String) {
        guard let url = URLComponents(string: link), url.scheme == "https",
              url.host == "huggingface.co", url.user == nil, url.password == nil, url.port == nil,
              url.percentEncodedPath.hasPrefix("/") else { return nil }
        var parts = String(url.percentEncodedPath.dropFirst()).components(separatedBy: "/")
        if parts.last == "" { parts.removeLast() }
        guard parts.count >= 2, !parts.contains(""), !parts[0].contains("%"), !parts[1].contains("%") else { return nil }
        model = HubModel(id: parts.prefix(2).joined(separator: "/"), downloads: nil, tags: nil, safetensors: nil)
        guard model.link != nil else { return nil }
        if parts.count == 2 { revision = nil; file = nil; return }
        guard parts.count >= 4, ["tree", "blob", "resolve"].contains(parts[2]) else { return nil }
        let ref = parts[3]
        guard ref == "main" || HubManifest.hex(ref, 40) else { return nil }
        revision = ref.lowercased()
        if parts[2] == "tree" {
            guard parts.count == 4 else { return nil }
            file = nil
        } else {
            let names = parts.dropFirst(4).compactMap { $0.removingPercentEncoding }
            guard names.count == parts.count - 4, !names.contains(where: { $0.contains("/") }),
                  GGUFVariant.validPath(names.joined(separator: "/")) else { return nil }
            file = names.joined(separator: "/")
        }
    }

    func choices() async throws -> ([GGUFVariant], MLXBundle?) {
        let suffix = revision.map { "/revision/" + $0 } ?? ""
        guard model.link != nil,
              let url = URL(string: "https://huggingface.co/api/models/\(model.id)\(suffix)?blobs=true")
        else { throw URLError(.badURL) }
        let data = try await ModelSearch.fetch(url)
        return try JSONDecoder().decode(HubManifest.self, from: data).choices(for: self)
    }
}

enum ModelSearch {
    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    // Only the pinned revision and asset in ZUN can be installed. Hub responses
    // contribute counters, never repository names, paths or checksums.
    struct Verified: Identifiable {
        enum Source { case gguf(GGUFVariant), mirai, inkling }
        let id, revision, label: String
        let source: Source
        var stats: Stats?
        struct Stats: Decodable {
            let id: String
            let downloadsAllTime, downloads, likes: Int?
        }
        func accepts(_ link: HubSelection) -> Bool {
            guard link.model.id == id, link.revision == nil || link.revision == "main" || link.revision == revision else { return false }
            guard let file = link.file else { return true }
            guard case .gguf(let variant) = source else { return false }
            return file == variant.path
        }
    }

    static func verified(_ query: String, mirai: Bool) -> [Verified] {
        var choices = SmartSelect.candidates.map {
            Verified(id: $0.repo, revision: $0.revision, label: $0.asset.name, source: .gguf($0))
        }
        if mirai {
            choices.append(Verified(id: "trymirai/\(Mirai.standard)", revision: Mirai.revision,
                                    label: "Qwen4 35B A3B · Mirai-M", source: .mirai))
        }
        choices.append(Verified(id: "trymirai/\(InklingSource.folder)", revision: InklingSource.revision,
                                label: "Inkling Mini · Metal", source: .inkling))
        if query.contains("://") {
            guard let link = HubSelection(link: query) else { return [] }
            return choices.filter { $0.accepts(link) }
        }
        let words = query.split(whereSeparator: \.isWhitespace)
        return choices.filter { item in
            words.allSatisfy { (item.id + " " + item.label).localizedCaseInsensitiveContains(String($0)) }
        }
    }

    static func counters(_ item: Verified) async throws -> Verified.Stats {
        var url = URLComponents(string: "https://huggingface.co/api/models/\(item.id)")!
        url.queryItems = ["downloadsAllTime", "downloads", "likes"].map { URLQueryItem(name: "expand", value: $0) }
        let stats = try JSONDecoder().decode(Verified.Stats.self, from: await fetch(url.url!))
        guard stats.id == item.id else { throw URLError(.badServerResponse) }
        return stats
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

// Decode the repository and its file list once, even for mixed GGUF/MLX repositories.
struct HubManifest: Decodable {
    struct File: Decodable {
        struct LFS: Decodable { let sha256: String; let size: Int64 }
        let rfilename: String
        let size: Int64?
        let lfs: LFS?
        let blobId: String?

        private enum CodingKeys: CodingKey { case rfilename, size, lfs, blobId }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            rfilename = try fields.decode(String.self, forKey: .rfilename)
            size = try fields.decodeIfPresent(Int64.self, forKey: .size)
            lfs = try fields.decodeIfPresent(LFS.self, forKey: .lfs)
            // Only non-LFS metadata needs a Git blob ID. Weights always require LFS.
            blobId = lfs == nil ? (try? fields.decode(String.self, forKey: .blobId)) : nil
        }

        var lfsDigest: String? {
            guard let lfs, lfs.size == size, HubManifest.hex(lfs.sha256, 64) else { return nil }
            return lfs.sha256.lowercased()
        }

        var ggufAsset: InklingSource.Asset? {
            guard GGUFVariant.validPath(rfilename), let name = rfilename.split(separator: "/").last,
                  let size, (24...(1 << 40)).contains(size), let hash = lfsDigest else { return nil }
            return .init(name: String(name), size: size, hash: hash)
        }
    }

    struct MLXInfo: Decodable {
        struct Config: Decodable { let model_type: String? }
        let library_name: String?
        let tags: [String]?
        let config: Config?
    }

    let sha: String
    let siblings: [File]
    let mlx: MLXInfo?

    static func hex(_ value: String, _ count: Int) -> Bool {
        value.utf8.count == count && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    private enum CodingKeys: CodingKey { case sha, siblings }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        sha = try fields.decode(String.self, forKey: .sha)
        guard Self.hex(sha, 40) else { throw URLError(.badServerResponse) }
        siblings = try fields.decode([File].self, forKey: .siblings)
        // A malformed MLX config must not hide valid GGUF variants.
        mlx = try? MLXInfo(from: decoder)
    }

    func choices(for selection: HubSelection) -> ([GGUFVariant], MLXBundle?) {
        guard selection.revision == nil || selection.revision == "main" || selection.revision == sha
        else { return ([], nil) }
        var seen = Set<String>()
        let variants = siblings.compactMap { file -> GGUFVariant? in
            let path = file.rfilename
            guard selection.file == nil || selection.file == path,
                  let asset = file.ggufAsset, seen.insert(path).inserted else { return nil }
            return GGUFVariant(repo: selection.model.id, revision: sha, path: path, asset: asset)
        }.sorted { $0.asset.size < $1.asset.size }
        guard selection.file == nil else { return (variants, nil) }
        return (variants, try? MLXBundle.parse(self, model: selection.model))
    }
}

struct GGUFVariant: Identifiable {
    let repo, revision, path: String
    let asset: InklingSource.Asset
    var id: String { path }
    var folder: String { "GGUF-" + asset.hash }

    func installed(in files: [GGUFModel]) -> GGUFModel? {
        files.first { file in
            file.size == asset.size && file.file.deletingLastPathComponent().lastPathComponent == folder
        }
    }

    static func validPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.count <= 512 && parts.allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && $0.count <= 240 &&
                $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_. +".contains($0)) }
        } && GGUFModel.candidate(path)
    }
}

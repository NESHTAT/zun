import Foundation

struct MLXBundle {
    let repo, revision: String
    let architecture: String
    let assets: [InklingSource.Asset]
    let total: Int64
    var folder: String { repo.replacingOccurrences(of: "/", with: "--") }

    private struct Manifest: Decodable {
        struct Config: Decodable { let model_type: String? }
        struct File: Decodable {
            struct LFS: Decodable { let sha256: String; let size: Int64 }
            let rfilename: String
            let size: Int64?
            let blobId: String?
            let lfs: LFS?
        }
        let sha: String
        let library_name: String?
        let tags: [String]?
        let config: Config?
        let siblings: [File]
    }

    static func parse(_ data: Data, model: HubModel) throws -> Self {
        let info = try JSONDecoder().decode(Manifest.self, from: data)
        func hex(_ value: String, _ count: Int) -> Bool {
            value.utf8.count == count && value.allSatisfy { $0.isASCII && $0.isHexDigit }
        }
        let types = ["qwen2", "qwen3", "qwen3_moe", "qwen3_5", "qwen3_5_moe", "llama", "mistral"]
        guard model.link != nil, !model.id.hasPrefix("."), hex(info.sha, 40),
              info.library_name == "mlx" || info.tags?.contains("mlx") == true,
              let architecture = info.config?.model_type, types.contains(architecture) else { throw URLError(.unsupportedURL) }
        let required: Set<String> = ["config.json", "tokenizer.json", "tokenizer_config.json"]
        let index = "model.safetensors.index.json"
        let permitted = required.union([index, "generation_config.json", "special_tokens_map.json",
            "added_tokens.json", "vocab.json", "merges.txt", "chat_template.jinja", "LICENSE", "LICENSE.md"])
        var metadata = [InklingSource.Asset](), weights = [InklingSource.Asset]()
        var names = Set<String>()
        var total: Int64 = 0
        for file in info.siblings {
            let name = file.rfilename
            let weight = name.hasPrefix("model") && name.hasSuffix(".safetensors")
            guard weight || permitted.contains(name) else { continue }
            guard names.insert(name).inserted, let size = file.size, size > 0 else {
                throw InklingSource.Failure.integrity
            }
            let hash: String
            if let lfs = file.lfs {
                guard lfs.size == size, hex(lfs.sha256, 64) else { throw InklingSource.Failure.integrity }
                hash = lfs.sha256
            } else {
                guard !weight, let blob = file.blobId, hex(blob, 40) else { throw InklingSource.Failure.integrity }
                hash = blob
            }
            let asset = InklingSource.Asset(name: name, size: size, hash: hash.lowercased())
            if weight {
                guard name == "model.safetensors" ||
                        name.range(of: #"^model-[0-9]{5}-of-[0-9]{5}\.safetensors\z"#, options: .regularExpression) != nil,
                      (16...(1 << 40)).contains(size), weights.count < 256 else { throw InklingSource.Failure.integrity }
                weights.append(asset)
            } else {
                let limit = name == "tokenizer.json" ? 64 : name == "chat_template.jinja" ? 1 : 16
                guard size <= Int64(limit << 20) else { throw InklingSource.Failure.integrity }
                metadata.append(asset)
            }
            total += size
        }
        guard required.isSubset(of: names), !weights.isEmpty,
              names.contains("model.safetensors") ? weights.count == 1 : names.contains(index)
        else { throw InklingSource.Failure.integrity }
        return Self(repo: model.id, revision: info.sha, architecture: architecture, assets: metadata + weights, total: total)
    }

    // Called after verifying the small files and before requesting any weights.
    func validateMetadata(_ stage: URL) throws {
        func object(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: stage.appendingPathComponent(name))
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw InklingSource.Failure.integrity
            }
            return obj
        }
        let config = try object("config.json"), tokenizer = try object("tokenizer_config.json")
        for item in [config, tokenizer] {
            guard item["auto_map"] == nil, item["model_file"] == nil, item["custom_pipelines"] == nil,
                  item["trust_remote_code"] as? Bool != true else { throw InklingSource.Failure.integrity }
        }
        let names = Set(assets.map(\.name))
        guard config["model_type"] as? String == architecture,
              let q = config["quantization"] as? [String: Any],
              [2, 3, 4, 5, 6, 8].contains(q["bits"] as? Int ?? 0),
              [32, 64, 128].contains(q["group_size"] as? Int ?? 0),
              q["mode"] == nil || q["mode"] as? String == "affine",
              names.contains("chat_template.jinja") || !(tokenizer["chat_template"] as? String ?? "").isEmpty
        else { throw InklingSource.Failure.integrity }
        let index = "model.safetensors.index.json"
        if names.contains(index) {
            guard let map = try object(index)["weight_map"] as? [String: String],
                  Set(map.values) == Set(names.filter { $0.hasSuffix(".safetensors") })
            else { throw InklingSource.Failure.integrity }
        }
    }
}

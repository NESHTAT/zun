import Foundation

struct MLXBundle {
    let repo, revision: String
    let architecture: String
    let assets: [InklingSource.Asset]
    let total: Int64
    var folder: String { repo.replacingOccurrences(of: "/", with: "--") }

    static func parse(_ info: HubManifest, model: HubModel) throws -> Self {
        let types = ["qwen2", "qwen3", "qwen3_moe", "qwen3_5", "qwen3_5_moe", "llama", "mistral"]
        guard model.link != nil, !model.id.hasPrefix("."), let mlx = info.mlx,
              mlx.library_name == "mlx" || mlx.tags?.contains("mlx") == true,
              let architecture = mlx.config?.model_type, types.contains(architecture) else { throw URLError(.unsupportedURL) }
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
            if let digest = file.lfsDigest {
                hash = digest
            } else {
                guard file.lfs == nil, !weight, let blob = file.blobId, HubManifest.hex(blob, 40)
                else { throw InklingSource.Failure.integrity }
                hash = blob.lowercased()
            }
            let asset = InklingSource.Asset(name: name, size: size, hash: hash)
            if weight {
                guard (16...(1 << 40)).contains(size), weights.count < 256 else { throw InklingSource.Failure.integrity }
                weights.append(asset)
            } else {
                let limit = name == "tokenizer.json" ? 64 : name == "chat_template.jinja" ? 1 : 16
                guard size <= Int64(limit << 20) else { throw InklingSource.Failure.integrity }
                metadata.append(asset)
            }
            total += size
        }
        // Partial downloads are addressed by digest. Two shards cannot share a path.
        guard required.isSubset(of: names), !weights.isEmpty, Set(weights.map(\.hash)).count == weights.count
        else { throw InklingSource.Failure.integrity }
        if names.contains("model.safetensors") {
            guard weights.count == 1 else { throw InklingSource.Failure.integrity }
        } else {
            // Derive the expected names from the bounded file count, not a remote suffix.
            guard names.contains(index) else { throw InklingSource.Failure.integrity }
            for part in 1...weights.count {
                let expected = String(format: "model-%05d-of-%05d.safetensors", part, weights.count)
                guard names.contains(expected) else { throw InklingSource.Failure.integrity }
            }
        }
        return Self(repo: model.id, revision: info.sha, architecture: architecture, assets: metadata + weights, total: total)
    }

    // Foundation collapses duplicate JSON keys, including escaped spellings.
    // In valid UTF-8 JSON each colon outside a string represents one member.
    private static func indexHasUniqueKeys(_ data: Data, object: [String: Any]) -> Bool {
        var quoted = false, escaped = false, members = 0
        for byte in data {
            if byte == 0 { return false } // Exclude UTF-16/32 auto-detection.
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { members += 1 }
        }
        func count(_ value: Any) -> Int {
            if let dict = value as? [String: Any] {
                return dict.values.reduce(dict.count) { $0 + count($1) }
            }
            if let array = value as? [Any] {
                return array.reduce(0) { $0 + count($1) }
            }
            return 0
        }
        return members == count(object)
    }

    // Called after verifying the small files and before requesting any weights.
    func validateMetadata(_ stage: URL) throws {
        let index = "model.safetensors.index.json"
        func object(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: stage.appendingPathComponent(name))
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  name != index || Self.indexHasUniqueKeys(data, object: obj) else {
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
        if names.contains(index) {
            guard let map = try object(index)["weight_map"] as? [String: String],
                  map[""] == nil,
                  Set(map.values) == Set(names.filter { $0.hasSuffix(".safetensors") })
            else { throw InklingSource.Failure.integrity }
        }
    }
}

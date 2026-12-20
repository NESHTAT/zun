import AppKit

// The app build compiles the window and menu views separately.
@main
enum MLXBundleTests {
    @MainActor static func main() async throws {
        checkPortReuse()
        let muse = GGUFModel(file: URL(fileURLWithPath: "/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"), size: 15_686_273_440, museGlimmer: true)
        precondition(muse.museGlimmer && GGUFModel.candidate(muse.file.lastPathComponent))
        precondition(!GGUFModel.candidate("extra/dflash-" + muse.file.lastPathComponent))
        precondition(!GGUFModel.candidate("mmproj-" + muse.file.lastPathComponent))
        precondition(muse.estimate(available: 19*gib).status == "BLOCKED")
        precondition(muse.estimate(available: 20*gib).status == "PREFLIGHT_OK")
        let suite = "studio-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let last = LastModel(defaults: defaults)
        let root = URL(fileURLWithPath: "/models")
        let other = GGUFModel(file: root.appendingPathComponent(muse.file.lastPathComponent),
                              size: muse.size, museGlimmer: true)
        last.remember(other.file, mode: "gguf")
        precondition(last.restore(root: root, files: [muse, other], entries: []) == .gguf(other.id))
        precondition(last.restore(root: root, files: [muse], entries: []) == nil)
        let folder = ModelFolder(name: "demo", missing: [], mlx: false)
        last.remember(root.appendingPathComponent(folder.name), mode: "server")
        precondition(last.restore(root: root, files: [], entries: [folder]) == .folder("demo", server: true))
        precondition(last.restore(root: root.appendingPathComponent("another"), files: [], entries: [folder]) == nil)
        let broken = ModelFolder(name: "demo", missing: ["config.json"], mlx: false)
        precondition(last.restore(root: root, files: [], entries: [broken]) == nil)
        if let root = ProcessInfo.processInfo.environment["ZUN_MUSE_GGUF_ROOT"] {
            let models = GGUFModel.scan(URL(fileURLWithPath: root, isDirectory: true))
            let local = models.filter { $0.museGlimmer && $0.size == muse.size }
            precondition(local.count == 1)
            let plan = try local[0].plan()
            print("Muse GGUF catalog:", local[0].title, plan.status, plan.summary)
        }
        let end = try JSONDecoder().decode(Completion.self, from: Data(#"{"choices":[{"finish_reason":"length"}]}"#.utf8))
        precondition(end.choices.first?.finish_reason == "length")
        let overflow = Completion.failure(status: 400, data: Data(
            #"{"error":{"type":"exceed_context_size_error","message":"private prompt"}}"#.utf8))
        precondition(overflow.localizedDescription.contains(text("new chat", "новый чат")))
        precondition(!overflow.localizedDescription.contains("private prompt"))
        let invalid = Completion.failure(status: 503, data: Data("private path".utf8))
        precondition(invalid.localizedDescription.contains("503") && !invalid.localizedDescription.contains("private"))
        let stats = try JSONDecoder().decode(Completion.self, from: Data("""
        {"choices":[],"usage":{"prompt_tokens":42,"completion_tokens":9,"prompt_tokens_details":{"cached_tokens":3}},
         "timings":{"prompt_ms":125.5,"predicted_n":9,"predicted_per_second":12.5}}
        """.utf8))
        precondition(stats.choices.isEmpty && stats.usage?.completion_tokens == 9)
        precondition(stats.usage?.prompt_tokens_details?.cached_tokens == 3 && stats.timings?.decodeRate == 12.5)
        precondition(Completion.Timings(prompt_ms: nil, predicted_n: 1, predicted_per_second: 9999).decodeRate == nil)
        let estimate = Estimate(qwen4: nil, context: 4096, weightsBytes: 18*gib, kvBytes: gib,
                                historyBytes: 0, reserveBytes: 3*gib, totalBytes: 22*gib)
        func plan(_ kind: String, _ free: Int64?) throws -> ServerPlan {
            let weights = Weights(fileBytes: 18*gib, tensors: 100, shards: 4, modelType: kind, bits: 4)
            return try MLXChat.plan(inspection: Inspection(weights: weights, estimate: estimate), name: "test", free: free)
        }
        let low = try plan("qwen3_5", 19*gib)
        precondition(low.status == "BLOCKED" && low.problems.isEmpty)
        precondition(low.memory_estimate?.scenarios.first?.margin_gib == -3)
        let fits = try plan("qwen3_5", 22*gib)
        precondition(fits.status == "PREFLIGHT_OK")
        let unsupported = try plan("qwen4_moe", 32*gib)
        precondition(unsupported.status == "BLOCKED" && !unsupported.problems.isEmpty)
        precondition((try? plan("qwen3_5", nil)) == nil)
        let model = HubModel(id: "example/tiny", downloads: nil, tags: nil, safetensors: nil)
        let digest = String(repeating: "a", count: 64)
        let revision = String(repeating: "b", count: 40)
        let link = "https://huggingface.co/example/tiny"
        let pinned = HubSelection(link: "\(link)/blob/\(revision)/v1/Q4%20K.gguf?download=true#preview")
        let variant = GGUFVariant(repo: model.id, revision: revision, path: "v1/Q4 K.gguf",
                                  asset: .init(name: "Q4 K.gguf", size: 1024, hash: digest))
        precondition(pinned?.accepts(variant) == true)
        precondition(HubSelection(link: "\(link)/resolve/main/v1/Q4%20K.gguf")?.accepts(variant) == true)
        precondition(HubSelection(link: "\(link)/tree/main/")?.accepts(variant) == true)
        precondition(HubSelection(link: "\(link)/blob/main/v2/Q4%20K.gguf")?.accepts(variant) == false)
        let changed = GGUFVariant(repo: model.id, revision: String(repeating: "c", count: 40),
                                  path: variant.path, asset: variant.asset)
        precondition(pinned?.accepts(changed) == false)
        for path in ["../x.gguf", "%2e%2e/x.gguf", "sub%2Fx.gguf", "mmproj-x.gguf", "dflash-x.gguf",
                     "x-00001-of-00002.gguf", "x.py", ""] {
            precondition(HubSelection(link: "\(link)/resolve/main/\(path)") == nil)
        }
        precondition(HubSelection(link: "https://huggingface.co.example.org/example/tiny") == nil)
        precondition(HubSelection(link: "\(link)/resolve/unknown/file.gguf") == nil)
        let duplicate = GGUFModel(file: root.appendingPathComponent("Q4 K.gguf"), size: 1024, museGlimmer: false)
        let verified = GGUFModel(file: root.appendingPathComponent(variant.folder).appendingPathComponent("renamed.gguf"),
                                 size: 1024, museGlimmer: false)
        precondition(variant.installed(in: [duplicate, verified])?.id == verified.id)
        precondition(variant.installed(in: [duplicate]) == nil)
        let weights = "model.safetensors"
        let index = "model.safetensors.index.json"
        func manifest(_ name: String, hash: String, extra: [String] = []) throws -> MLXBundle {
            var files: [[String: Any]] = [
                ["rfilename": name, "size": 42, "lfs": ["size": 42, "sha256": hash]]
            ]
            for path in ["config.json", "tokenizer.json", "tokenizer_config.json", "custom.py", "../config.json"] + extra {
                files.append(["rfilename": path, "size": 6, "blobId": revision])
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "sha": revision, "library_name": "mlx", "config": ["model_type": "qwen2"], "siblings": files
            ])
            return try MLXBundle.parse(data, model: model)
        }
        let bundle = try manifest(weights, hash: digest)
        precondition(bundle.total == 60 && bundle.assets.count == 4 && bundle.assets.last?.name == weights)
        precondition((try? manifest(weights, hash: revision)) == nil)
        precondition((try? manifest("model/../model.safetensors", hash: digest)) == nil)
        precondition((try? manifest(weights, hash: digest, extra: ["config.json"])) == nil)
        let part = "model-00001-of-00001.safetensors"
        precondition((try? manifest(part, hash: digest)) == nil)
        let split = try manifest(part, hash: digest, extra: [index])
        let fs = FileManager.default
        let tmp = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: tmp) }
        try checkGGUF(tmp, officialName: muse.file.lastPathComponent)
        func write(_ file: String, _ body: String) throws {
            try Data(body.utf8).write(to: tmp.appendingPathComponent(file))
        }
        try write("config.json", #"{"model_type":"qwen2","quantization":{"bits":4,"group_size":64}}"#)
        try write("tokenizer_config.json", #"{"chat_template":"test"}"#)
        try bundle.validateMetadata(tmp)
        try write(index, #"{"weight_map":{"x":"absent.safetensors"}}"#)
        precondition((try? split.validateMetadata(tmp)) == nil)
        try write(index, "{\"weight_map\":{\"x\":\"\(part)\"}}")
        try split.validateMetadata(tmp)
        try write("tokenizer_config.json", #"{"auto_map":{"x":"custom"},"chat_template":"test"}"#)
        precondition((try? bundle.validateMetadata(tmp)) == nil)
        let blob = InklingSource.Asset(name: "merges.txt", size: 6, hash: "ce013625030ba8dba906f756967f9e9ca394464a")
        try write(blob.name, "hello\n")
        try blob.verify(tmp.appendingPathComponent(blob.name))
        try write(blob.name, "hEllo\n")
        precondition((try? blob.verify(tmp.appendingPathComponent(blob.name))) == nil)
        print("MLX manifest, metadata gate and Git blob checks passed")
        try await checkResume(tmp)
    }

    static func checkPortReuse() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        precondition(listener >= 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint in
                precondition(Darwin.bind(listener, endpoint, length) == 0)
                precondition(getsockname(listener, endpoint, &length) == 0)
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        precondition(listen(listener, 2) == 0)
        precondition(!GGUFModel.portAvailable(port))
        close(listener)
        precondition(GGUFModel.portAvailable(port))
    }

    static func checkGGUF(_ tmp: URL, officialName: String) throws {
        var header = Data("GGUF".utf8)
        func integer<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        func string(_ value: String) {
            integer(UInt64(value.utf8.count))
            header.append(contentsOf: value.utf8)
        }
        integer(UInt32(3)); integer(UInt64(731)); integer(UInt64(4))
        string("general.name"); integer(UInt32(8)); string("renamed")
        string("general.architecture"); integer(UInt32(8)); string("muse-glimmer")
        string("muse-glimmer.block_count"); integer(UInt32(4)); integer(UInt32(52))
        string("muse-glimmer.embedding_length"); integer(UInt32(4)); integer(UInt32(6656))
        let renamed = tmp.appendingPathComponent("renamed.gguf")
        try header.write(to: renamed)
        let model = try GGUFModel.inspect(renamed)
        precondition(model.museGlimmer)
        header[header.count - 1] = 1
        try header.write(to: renamed)
        precondition((try? model.plan()) == nil)
        let impostor = tmp.appendingPathComponent(officialName)
        header.removeSubrange(24...)
        integer(UInt64.max)
        try header.write(to: impostor)
        let generic = try GGUFModel.inspect(impostor)
        precondition(!generic.museGlimmer)
    }

    static func checkResume(_ tmp: URL) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WeightProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let asset = InklingSource.Asset(name: "tiny.gguf", size: 6,
            hash: "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03")
        let partial = WeightTransfer.path(tmp, asset)
        func fetch(_ route: String, retries: Int = 0) async throws {
            try await WeightTransfer.fetch(session: session, url: URL(string: "https://example.invalid/" + route)!,
                                           asset: asset, partial: partial, retries: retries) { _ in }
        }
        do { try await fetch("interrupted"); preconditionFailure("accepted interrupted transfer") }
        catch let error as URLError { precondition(error.code == .networkConnectionLost) }
        let empty = try WeightTransfer.saved(partial, size: asset.size)
        precondition(empty == 0)
        do { try await fetch("truncated"); preconditionFailure("accepted truncated body") }
        catch let error as URLError { precondition(error.code == .networkConnectionLost) }
        let prefix = try Data(contentsOf: partial)
        precondition(prefix == Data("hel".utf8))
        for route in ["wrong-range", "ignored-range", "too-long"] {
            do { try await fetch(route); preconditionFailure("accepted invalid response") }
            catch is InklingSource.Failure {}
            let bytes = try Data(contentsOf: partial)
            precondition(bytes == Data("hel".utf8))
        }
        try await fetch("resume")
        try await fetch("must-not-fetch")
        let data = try Data(contentsOf: partial)
        precondition(data == Data("hello\n".utf8))
        try Data("bad".utf8).write(to: partial)
        do { try await fetch("resume"); preconditionFailure("accepted invalid SHA-256") }
        catch InklingSource.Failure.integrity {}
        let saved = try WeightTransfer.saved(partial, size: asset.size)
        precondition(saved == 0)
        try await fetch("auto-resume", retries: 1)
        let resumed = try Data(contentsOf: partial)
        precondition(resumed == data)
        try WeightTransfer.discard(tmp, asset: asset)
        try await fetch("full")
        let link = tmp.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: partial)
        precondition((try? WeightTransfer.saved(link, size: asset.size)) == nil)
        let writer = open(partial.path, O_WRONLY | O_NONBLOCK | O_EXLOCK)
        precondition(writer >= 0)
        do { try WeightTransfer.discard(tmp, asset: asset); preconditionFailure("deleted active download") }
        catch InklingSource.Failure.integrity {}
        close(writer)
        let preserved = try Data(contentsOf: partial)
        precondition(preserved == data)
        try WeightTransfer.discard(tmp, asset: asset)
        precondition(!FileManager.default.fileExists(atPath: partial.path))
        let unrelated = tmp.appendingPathComponent("unrelated")
        try data.write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: partial, withDestinationURL: unrelated)
        do { try WeightTransfer.discard(tmp, asset: asset); preconditionFailure("deleted symlink") }
        catch InklingSource.Failure.integrity {}
        let untouched = try Data(contentsOf: unrelated)
        precondition(untouched == data)
        print("Range resume, length, SHA-256, full download, reuse and link checks passed")
    }
}

private final class WeightProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let route = url.lastPathComponent
        precondition(route != "must-not-fetch")
        let range = request.value(forHTTPHeaderField: "Range")
        let initial = route == "auto-resume" && range == nil
        precondition(initial || ["full", "interrupted", "truncated"].contains(route) ? range == nil : range == "bytes=3-")
        if route == "interrupted" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if route == "truncated" || initial {
            // A transport error may discard queued data before URLSession delivers it.
            // End an unknown-length response normally to exercise the size check
            // after the delegate has actually written the prefix.
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("hel".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let full = route == "full" || route == "ignored-range"
        let bytes = Data((full ? "hello\n" : "lo\n").utf8)
        var headers = ["Content-Length": route == "too-long" ? "4" : String(bytes.count)]
        if !full { headers["Content-Range"] = route == "wrong-range" ? "bytes 2-4/6" : "bytes 3-5/6" }
        let response = HTTPURLResponse(url: url, statusCode: full ? 200 : 206, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

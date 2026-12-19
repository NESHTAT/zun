import Foundation
import Darwin

// Rust has already checked the complete safetensors index for duplicate
// names, byte lengths, overlaps and gaps. Require the exact Mini shapes here.
struct Request: Decodable {
    struct Tensor: Decodable {
        let dtype: String
        let shape, data_offsets: [Int]
    }
    struct Sample {
        let prefix: PrefixLayer?
        let embedding: InputEmbedding?
        let router: Router?
        let block: Block?
        let mapped: Projection?
    }
    let file: MappedWeights.Identity
    let tensors: [String: Tensor]
    let layers, prompt: [Int]
    let source: String
    let check, interactive, stream, stableSwap: Bool
    let limit: Int
    let adapter: AdapterData?
    let paired: Bool?
    let pairedInt8: Bool?
    let profile: Bool?
    let overlap: Bool?
}

final class Checkpoint {
    enum Failure: Error { case tensor(String), invalidMap, invalidFloat, invalidFile }
    private let index: Request
    private let handle: FileHandle
    private var used = Set<String>()
    private var constants: [String: [Float]] = [:]

    init(_ request: Request, path: String) throws {
        index = request
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalidFile }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              UInt64(UInt32(bitPattern: info.st_dev)) == request.file.device,
              info.st_ino == request.file.inode, info.st_size == request.file.length
        else { throw Failure.invalidFile }
    }

    private func offset(_ name: String, _ dtype: String, _ shape: [Int]) throws -> Int {
        guard let t = index.tensors[name], t.dtype == dtype, t.shape == shape,
              t.data_offsets.count == 2, t.data_offsets[0] >= 0, t.data_offsets[0] % 4 == 0,
              t.data_offsets[1] <= index.file.length else { throw Failure.tensor(name) }
        used.insert(name)
        return t.data_offsets[0]
    }

    private func read(_ start: Int, _ count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(start))
        guard let data = try handle.read(upToCount: count), data.count == count else { throw Failure.invalidFile }
        return data
    }

    private func floats(_ name: String, _ shape: [Int]) throws -> [Float] {
        let start = try offset(name, "F32", shape)
        if let hit = constants[name] { return hit }
        let data = try read(start, shape.reduce(4, *))
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard values.allSatisfy(\.isFinite) else { throw Failure.invalidFloat }
        constants[name] = values
        return values
    }

    private func permutation(_ key: String) throws -> Int {
        let start = try offset(key, "U32", [200058])
        let data = try read(start, 200058 * 4)
        try data.withUnsafeBytes { bytes in
            var seen = [Bool](repeating: false, count: 200058)
            for value in bytes.bindMemory(to: UInt32.self) {
                let i = Int(value)
                guard i < seen.count, !seen[i] else { throw Failure.invalidMap }
                seen[i] = true
            }
        }
        return start
    }

    private func embedding(_ token: Int) throws -> InputEmbedding {
        let root = "decoder.embedding.input_embedding"
        let q = root + ".quantized"
        return try InputEmbedding(token: token, positions: permutation(q + ".row_positions"),
            signs: offset(root + ".incoherence_signs.output_signs", "I32", [2304]),
            codes8: offset(q + ".parts.0.weights", "U8", [9984,2304]),
            scales8: offset(q + ".parts.0.scales", "BF16", [9984,36]),
            codes4: offset(q + ".parts.1.weights", "U8", [190074,1152]),
            scales4: offset(q + ".parts.1.scales", "BF16", [190074,36]),
            zeros4: offset(q + ".parts.1.zero_points", "U8", [190074,18]))
    }

    private func vocabulary() throws -> Vocabulary {
        let root = "decoder.embedding.output_embedding"
        let a = root + ".parts.0", b = root + ".parts.1"
        return try Vocabulary(positions: permutation(root + ".row_positions"),
            signs8: offset(a + ".incoherence_signs.input_signs", "I32", [2304]),
            codes8: offset(a + ".quantized.weights", "U8", [9984,2304]),
            scales8: offset(a + ".quantized.scales", "BF16", [36,9984]),
            signs4: offset(b + ".incoherence_signs.input_signs", "I32", [2304]),
            codes4: offset(b + ".quantized.weights", "U8", [190074,1152]),
            scales4: offset(b + ".quantized.scales", "BF16", [36,190076]),
            zeros4: offset(b + ".quantized.zero_points", "U8", [36,95038]))
    }

    private func projection(_ name: String, _ rows: Int, _ width: Int, inverse: Bool) throws -> Request.Projection {
        let w = name + ".weights"
        return try Request.Projection(file: index.file, rows: rows,
            packed: offset(w + ".quantized.weights", "U8", [rows,width]),
            scales: offset(w + ".quantized.scales", "BF16", [width / 64,rows]), global: nil,
            signs: offset(w + ".incoherence_signs.input_signs", "I32", [width]),
            outputSigns: inverse ? offset(w + ".incoherence_signs.output_signs", "I32", [rows]) : nil)
    }

    private func gate(_ name: String, _ slot: Int, shared: Bool) throws -> GateLayout {
        let root = name + ".connection.message_gates"
        let key = root + ".gates.\(slot)"
        let hidden = try offset(root + ".hidden_projections.\(shared ? 0 : slot).weights.weights",
                                "BF16", [shared ? 192 : 64,2304])
        return try GateLayout(query: offset(key + ".scaled_query", "F32", [2304]),
            hidden: hidden + (shared ? slot * 64 * 2304 * 2 : 0),
            message: offset(key + ".message_projection.weights.weights", "BF16", [64,2304]),
            coefficients: offset(key + ".forget_gain_weights", "F32", [2,2304,64]))
    }

    private func router(_ root: String, int4: Bool) throws -> Request.Router {
        func bank(_ name: String, _ width: Int) throws -> SelectedExperts.Projection {
            let w = root + ".routed_experts." + name + "_projection.weights"
            let q = int4 ? w + ".quantized" : w
            return try SelectedExperts.Projection(
                packed: offset(q + ".weights", "U8", [128,2304,width / 2]),
                scales: offset(q + ".scales", int4 ? "BF16" : "F8_E4M3",
                               int4 ? [128,width / 64,2304] : [128,2304,width / 16]),
                global: int4 ? nil : offset(w + ".global_scale", "F32", [128]),
                zeros: int4 ? offset(q + ".zero_points", "U8", [128,width / 64,1152]) : nil,
                inputSigns: int4 ? offset(w + ".incoherence_signs.input_signs", "I32", [width]) : nil,
                outputSigns: int4 ? offset(w + ".incoherence_signs.output_signs", "I32", [128,2304]) : nil)
        }
        let r = root + ".router.weights"
        return try Request.Router(experts: SelectedExperts.Layer(up: bank("up",2304), down: bank("down",1152)),
            file: index.file, matrix: offset(r + (int4 ? ".quantized.weights" : ".weights"), "BF16", [128,2304]),
            bias: offset(root + ".expert_bias", "F32", [128]),
            signs: int4 ? offset(r + ".incoherence_signs.input_signs", "I32", [2304]) : nil)
    }

    func prepare() throws -> [Request.Sample] {
        _ = try ChatBudget.positions(prompt: index.prompt.count, limit: index.limit, interactive: index.interactive)
        guard index.layers.count == 48, let first = index.prompt.first
        else { throw CheckError.invalidDispatch }
        var samples: [Request.Sample] = []
        for (i,id) in index.layers.enumerated() {
            let full = id % 6 == 5, repeatPass = (18..<42).contains(i), last = i == 47
            let root = "decoder.transformer.layers.\(id)"
            let mixer = root + ".mixer", mlp = root + ".mlp", body = mixer + ".body"
            var inputs = [try projection(body + ".qkvg_projection", full ? 6552 : 8600, 2304, inverse: false)]
            if full {
                for j in 0..<2 {
                    inputs.append(try projection(body + ".key_value_projections.\(j)", 1056, 2304, inverse: true))
                }
            }
            let block = try Request.Block(stack: 0, stride: 1, position: 0,
                step: MetalKV.Step(capacity: 1, written: 0, first: 0, count: 1),
                keyFilter: floats(body + ".key_conv.weights", [1024,4]),
                valueFilter: floats(body + ".value_conv.weights", [1024,4]),
                profiles: floats(body + ".relative_profiles", [16,1024]))
            let gates = try repeatPass ? (0..<3).map { try gate(mixer, $0, shared: !full) } : []
            let prefix = try PrefixLayer(layer: id,
                queries: id == 0 ? [] : floats(mixer + ".connection.scaled_queries", [inputs.count,2304]),
                filter: floats(mixer + ".output_conv.weights", [2304,4]),
                mlpFilter: floats(mlp + ".output_conv.weights", [2304,4]),
                query: floats(mlp + ".connection.scaled_query", [2304]),
                scale: id < 20 ? floats(mlp + ".pre_norm.scales", [2304]) : nil,
                head: last ? floats("decoder.transformer.residual_head.scaled_output_query", [2304]) : nil,
                vocabulary: last ? vocabulary() : nil, decodeSteps: last ? index.limit : nil,
                prompt: last ? index.prompt : nil, chatEOS: last ? 200006 : nil, followUp: nil,
                inputs: inputs, gates: gates, mlpGate: repeatPass ? gate(mlp, 0, shared: false) : nil)
            samples.append(try Request.Sample(prefix: prefix, embedding: i == 0 ? embedding(first) : nil,
                router: router(mlp + ".body", int4: id >= 20), block: block,
                mapped: projection(body + ".out_projection", 2304, 3072, inverse: true)))
        }
        guard used.count == index.tensors.count else { throw Failure.invalidFile }
        return samples
    }
}

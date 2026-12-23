import Foundation
import Metal

struct GateFixture: Decodable {
    let file: MappedWeights.Identity
    let input, left, right: [Float]
    let layout: GateLayout

    func encode(_ weights: MappedWeights, _ library: PipelineCache, _ command: MTLCommandBuffer) throws -> MTLBuffer {
        let device = command.device
        func upload(_ row: [Float]) throws -> MTLBuffer {
            guard row.count == 2304, let b = device.makeBuffer(bytes: row, length: 9216, options: .storageModeShared)
            else { throw CheckError.invalidDispatch }
            return b
        }
        return try layout.encode(weights, library, command, input: upload(input), previous: [upload(left), upload(right)])
    }
}

struct FirstLayer: Decodable {
    let position: Int
    let attention: Int
    let parameters: FirstLayerParameters?
}

struct FirstLayerParameters: Decodable {
    let mixerFilter: [Float]
    let query: [Float]
    let scale: [Float]
    let mlpFilter: [Float]
}

struct FirstLayerSequence {
    let mixer, mlp: OutputConv
    let query, scale: MTLBuffer

    init(_ layer: FirstLayerParameters, device: MTLDevice) throws {
        func upload(_ data: [Float], _ count: Int) throws -> MTLBuffer {
            guard data.count == count, let b = device.makeBuffer(bytes: data, length: count * 4, options: .storageModeShared)
            else { throw CheckError.invalidDispatch }
            return b
        }
        mixer = try OutputConv(upload(layer.mixerFilter, 9216))
        mlp = try OutputConv(upload(layer.mlpFilter, 9216))
        query = try upload(layer.query, 2304)
        scale = try upload(layer.scale, 2304)
    }
}

struct FirstLayerState {
    let running, mixed, normalized: MTLBuffer
    let mlp: OutputConv
    let position: Int

    init(_ sequence: FirstLayerSequence, position: Int, original: MTLBuffer,
         attention: MTLBuffer, library: PipelineCache, command: MTLCommandBuffer) throws {
        self.position = position
        mlp = sequence.mlp
        running = try sequence.mixer.step(attention, at: position, library: library, command: command)
        mixed = try layerRow(command.device)
        let e = try layerPass("inkling_first_read", library, command, [
            original, running, sequence.query, mixed
        ])
        e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        e.endEncoding()
        normalized = try layerNorm(mixed, scale: sequence.scale, library: library, command: command)
    }

    func finish(_ mixture: MTLBuffer, library: PipelineCache, command: MTLCommandBuffer) throws -> MTLBuffer {
        let dst = try layerRow(command.device)
        let update = try mlp.step(mixture, at: position, library: library, command: command)
        let e = try layerPass("inkling_first_write", library, command, [running, update, dst])
        e.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        e.endEncoding()
        return dst
    }
}

// Test-only adapter for Rust-generated fixtures and opt-in local projections.
struct Request: Decodable {
    struct Sample: Decodable {
        let prefix: PrefixLayer?
        let gate: GateFixture?
        let embedding: InputEmbedding?
        let firstLayer: FirstLayer?
        let normalizeInput: Bool?
        let router: Router?
        let block: Block?
        let cache: MetalKV.Step?
        let groups: UInt32?
        let window: UInt32?
        let zeroPrefix: Int?
        let values: [Float]?
        let sinks: [Float]?
        let taps: [Float]?
        let relative: [Float]?
        let profiles: [Float]?
        let mapped: Projection?
        let width: UInt32
        let epsilon: Float?
        let vector: [Float]?
        let input: [Float]?
        let packed: [UInt8]?
        let scales: [UInt8]?
        let bf16: [UInt16]?
        let signs: [Int32]?
        let global: Float?
        let scale: [Float]?
    }
    let kernel: String
    let source: String
    let cases: [Sample]
}

func run(_ request: Request) throws -> [[Float]] {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue(),
          let command = queue.makeCommandBuffer() else { throw CheckError.noDevice }
    let library = PipelineCache(try device.makeLibrary(source: request.source, options: nil))
    if request.kernel == "inkling_prefix" {
        return try inklingPrefix(request.cases, library: library, queue: queue)
    }
    let int8 = request.kernel == "int8_gemv" ? try Int8Projection(library: library) : nil
    let pipeline = try int8?.projection ?? library.pipeline(request.kernel)
    let lanes = pipeline.threadExecutionWidth
    let groups = 4
    let threads = groups * lanes
    guard lanes >= 4, threads <= pipeline.maxTotalThreadsPerThreadgroup else { throw CheckError.invalidDispatch }
    var cache: MetalKV?
    var results: [(MTLBuffer, Int)] = []
    var routeIDs: [Int: MTLBuffer] = [:]
    var originals: [MTLBuffer] = []
    var embeddings: [MTLBuffer] = []
    var firstSequence: FirstLayerSequence?
    var layers: [Int: FirstLayerState] = [:]
    var updates: [Int: MTLBuffer] = [:]
    var pending: [(Int, SelectedExperts.Layer, MTLBuffer)] = []
    var file: MappedWeights?
    var sequence: SequenceState?
    for sample in request.cases {
        var width = sample.width
        if request.kernel == "inkling_gate_blend" {
            guard let gate = sample.gate, gate.file == request.cases.first?.gate?.file,
                  let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"]
            else { throw CheckError.invalidDispatch }
            if file == nil { file = try MappedWeights(path: path, expected: gate.file, device: device) }
            guard let file else { throw CheckError.allocation }
            results.append((try gate.encode(file, library, command), 2304))
            continue
        }
        if request.kernel == "inkling_router" || sample.firstLayer != nil {
            let routerPipeline = try library.pipeline("inkling_router")
            guard routerPipeline.threadExecutionWidth == 32,
                  routerPipeline.maxTotalThreadsPerThreadgroup >= 128, width == 2304,
                  let ids = device.makeBuffer(length: 32, options: .storageModeShared),
                  let weights = device.makeBuffer(length: 32, options: .storageModeShared)
            else { throw CheckError.invalidDispatch }
            let input: MTLBuffer
            if let layer = sample.firstLayer {
                guard sample.router?.experts != nil, sample.vector == nil,
                      originals.indices.contains(layer.position), results.indices.contains(layer.attention),
                      results[layer.attention].1 == 2304 else { throw CheckError.invalidDispatch }
                if let params = layer.parameters {
                    guard layer.position == 0, firstSequence == nil else { throw CheckError.invalidDispatch }
                    firstSequence = try FirstLayerSequence(params, device: device)
                }
                guard let firstSequence else { throw CheckError.invalidDispatch }
                let state = try FirstLayerState(firstSequence, position: layer.position,
                                                original: originals[layer.position], attention: results[layer.attention].0,
                                                library: library, command: command)
                layers[results.count] = state
                input = state.normalized
            } else {
                guard let vector = sample.vector, vector.count == 2304,
                      let b = device.makeBuffer(bytes: vector, length: 9216, options: .storageModeShared)
                else { throw CheckError.invalidDispatch }
                input = b
            }
            guard let e = command.makeComputeCommandEncoder() else { throw CheckError.invalidDispatch }
            e.setComputePipelineState(routerPipeline)
            e.setBuffer(input, offset: 0, index: 1)
            e.setBuffer(weights, offset: 0, index: 2)
            e.setBuffer(input, offset: 0, index: 4)
            var rotate: UInt32 = 0
            if let router = sample.router {
                guard router.file == (request.cases.first?.router?.file ?? request.cases.first?.mapped?.file),
                      let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"]
                else { throw CheckError.invalidDispatch }
                if file == nil { file = try MappedWeights(path: path, expected: router.file, device: device) }
                guard let file else { throw CheckError.allocation }
                func bind(_ start: Int, _ bytes: Int, _ index: Int) throws {
                    let view = try file.cachedView(start: start, count: bytes)
                    e.setBuffer(view.buffer, offset: view.offset, index: index)
                }
                try bind(router.matrix, 128 * 2304 * 2, 0)
                try bind(router.bias, 128 * 4, 3)
                if let signs = router.signs {
                    rotate = 1
                    try bind(signs, 9216, 4)
                }
            } else {
                guard let bias = sample.values, bias.count == 128,
                      let zero = device.makeBuffer(length: 128 * 2304 * 2, options: .storageModeShared)
                else { throw CheckError.invalidDispatch }
                memset(zero.contents(), 0, zero.length)
                e.setBuffer(zero, offset: 0, index: 0)
                e.setBytes(bias, length: 512, index: 3)
            }
            e.setBytes(&rotate, length: 4, index: 5)
            e.setBuffer(ids, offset: 0, index: 6)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            e.endEncoding()
            if let layer = sample.router?.experts {
                pending.append((results.count, layer, input))
            }
            routeIDs[results.count] = ids
            results.append((weights, 8))
            continue
        }
        if let int8 {
            guard width > 0, width % 64 == 0 else { throw CheckError.invalidDispatch }
            let input: MTLBuffer
            if let block = sample.block {
                guard width == 3072, sample.mapped?.rows == 2304, sample.vector == nil
                else { throw CheckError.invalidDispatch }
                if block.position == 0 { sequence = try SequenceState(block, device: device) }
                guard let sequence else { throw CheckError.invalidDispatch }
                let (prepared, gated) = try sequenceAttention(block, state: sequence, results: results,
                                                              library: library, command: command)
                results.append((prepared, 5120))
                results.append((gated, 3072))
                input = gated
            } else if let embedding = sample.embedding {
                guard sample.vector == nil, sample.normalizeInput == true, width == 2304,
                      let m = sample.mapped, m.file == request.cases.first?.mapped?.file,
                      let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"]
                else { throw CheckError.invalidDispatch }
                if file == nil { file = try MappedWeights(path: path, expected: m.file, device: device) }
                let embeddingPipeline = try library.pipeline("inkling_embedding")
                guard let file else { throw CheckError.invalidDispatch }
                let b = try embedding.encode(file: file, pipeline: embeddingPipeline, command: command)
                originals.append(b)
                embeddings.append(b)
                input = try layerNorm(b, scale: nil, library: library, command: command)
            } else {
                guard let vector = sample.vector, vector.count == Int(width),
                      let b = device.makeBuffer(bytes: vector, length: vector.count * 4, options: .storageModeShared)
                else { throw CheckError.invalidDispatch }
                if sample.normalizeInput == true {
                    originals.append(b)
                    input = try layerNorm(b, scale: nil, library: library, command: command)
                } else {
                    input = b
                }
            }
            let rows: Int
            let codes, scales, signs: MappedWeights.View
            var outputSigns: MappedWeights.View?
            if let m = sample.mapped {
                guard let signOffset = m.signs, m.rows > 0, m.rows <= Int.max / Int(width),
                      m.file == request.cases.first?.mapped?.file,
                      let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"]
                else { throw CheckError.invalidDispatch }
                if file == nil { file = try MappedWeights(path: path, expected: m.file, device: device) }
                guard let file else { throw CheckError.allocation }
                rows = m.rows
                codes = try file.cachedView(start: m.packed, count: rows * Int(width))
                scales = try file.cachedView(start: m.scales, count: codes.count / 32)
                signs = try file.cachedView(start: signOffset, count: input.length)
                if let offset = m.outputSigns {
                    outputSigns = try file.cachedView(start: offset, count: rows * 4)
                }
            } else {
                guard let vector = sample.vector, let bytes = sample.packed, !bytes.isEmpty, bytes.count % vector.count == 0,
                      let factors = sample.bf16, factors.count == bytes.count / 64,
                      let polarity = sample.signs, polarity.count == vector.count,
                      polarity.allSatisfy({ $0 == 1 || $0 == -1 }) else { throw CheckError.invalidDispatch }
                rows = bytes.count / vector.count
                func copy<T>(_ values: [T]) throws -> MappedWeights.View {
                    let size = values.count * MemoryLayout<T>.stride
                    guard let b = values.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: size,
                                                                            options: .storageModeShared) })
                    else { throw CheckError.allocation }
                    return MappedWeights.View(buffer: b, offset: 0, count: size)
                }
                codes = try copy(bytes)
                scales = try copy(factors)
                signs = try copy(polarity)
            }
            let result = try int8.encode(command: command, input: input, rows: rows,
                                         codes: codes, scales: scales, signs: signs, outputSigns: outputSigns)
            results.append((result, rows))
            continue
        }
        if let step = sample.cache {
            guard request.kernel == "attention", width == 128, step.capacity <= (sample.window ?? step.capacity),
                  let kv = sample.groups, let key = sample.vector, let value = sample.values,
                  key.count == Int(kv) * 128, value.count == key.count, !key.isEmpty
            else { throw CheckError.invalidDispatch }
            if cache == nil {
                cache = try MetalKV(device: device, groups: kv, capacity: step.capacity, budget: 16 << 20)
            }
            let bytes = key.count * MemoryLayout<Float>.stride
            guard let cache, cache.groups == kv,
                  let k = device.makeBuffer(bytes: key, length: bytes, options: .storageModeShared),
                  let v = device.makeBuffer(bytes: value, length: bytes, options: .storageModeShared)
            else { throw CheckError.invalidDispatch }
            try cache.append(step, key: k, value: v, command: command)
        } else {
            cache = nil
        }
        guard let encoder = command.makeComputeCommandEncoder() else { throw CheckError.invalidDispatch }
        encoder.setComputePipelineState(pipeline)
        let x: MTLBuffer
        var offset = 0
        let count: Int
        if let m = sample.mapped {
            guard request.kernel == "nvfp4_gemv", width > 0, width % 16 == 0,
                  m.rows > 0, m.rows <= Int.max / Int(width), let globalOffset = m.global,
                  m.file == request.cases.first?.mapped?.file,
                  let path = ProcessInfo.processInfo.environment["ZUN_NVFP4_FILE"]
            else { throw CheckError.invalidDispatch }
            if file == nil { file = try MappedWeights(path: path, expected: m.file, device: device) }
            guard let file else { throw CheckError.allocation }
            count = m.rows * Int(width)
            let weights = try file.view(start: m.packed, count: count / 2)
            let scales = try file.view(start: m.scales, count: count / 16)
            let global = try file.view(start: globalOffset, count: MemoryLayout<Float>.size)
            x = weights.buffer
            offset = weights.offset
            encoder.setBuffer(scales.buffer, offset: scales.offset, index: 5)
            encoder.setBuffer(global.buffer, offset: global.offset, index: 6)
        } else if request.kernel == "nvfp4_gemv" {
            guard width > 0, width % 16 == 0, let packed = sample.packed, !packed.isEmpty,
                  let scales = sample.scales, scales.count * 8 == packed.count,
                  scales.allSatisfy({ $0 < 127 }), var global = sample.global, global.isFinite, global > 0
            else { throw CheckError.invalidDispatch }
            guard let bytes = device.makeBuffer(bytes: packed, length: packed.count, options: .storageModeShared),
                  let factors = device.makeBuffer(bytes: scales, length: scales.count, options: .storageModeShared)
            else { throw CheckError.allocation }
            encoder.setBuffer(factors, offset: 0, index: 5)
            encoder.setBytes(&global, length: MemoryLayout<Float>.size, index: 6)
            x = bytes
            count = packed.count * 2
        } else {
            guard let input = sample.input, !input.isEmpty else { throw CheckError.invalidDispatch }
            count = input.count
            guard let bytes = device.makeBuffer(bytes: input, length: count * MemoryLayout<Float>.stride,
                                                options: .storageModeShared) else { throw CheckError.allocation }
            x = bytes
        }
        guard width > 0, count > 0, count % Int(width) == 0 else { throw CheckError.invalidDispatch }
        let rows = count / Int(width)
        let operand: [Float]
        let outputs: Int
        let blocks: Int
        switch request.kernel {
        case "conv4":
            guard let weights = sample.vector, weights.count == Int(width) * 4,
                  var elements = UInt32(exactly: count) else { throw CheckError.invalidDispatch }
            encoder.setBytes(&elements, length: MemoryLayout<UInt32>.size, index: 4)
            var dynamicFilter: UInt32 = sample.taps == nil ? 0 : 1
            if let taps = sample.taps {
                guard width % 128 == 0, taps.count == count / 32,
                      let buffer = device.makeBuffer(bytes: taps, length: taps.count * 4, options: .storageModeShared)
                else { throw CheckError.invalidDispatch }
                encoder.setBuffer(buffer, offset: 0, index: 5)
            } else {
                encoder.setBuffer(x, offset: 0, index: 5)
            }
            encoder.setBytes(&dynamicFilter, length: 4, index: 6)
            operand = weights
            blocks = (count + threads - 1) / threads
            outputs = count
        case "attention":
            guard width == 128, lanes == 32, let kv = sample.groups, kv > 0,
                  var heads = UInt32(exactly: rows), heads % kv == 0,
                  var keys = sample.vector, !keys.isEmpty, keys.count % (Int(kv) * 128) == 0,
                  var values = sample.values, values.count == keys.count,
                  let sinks = sample.sinks, sinks.count == rows else { throw CheckError.invalidDispatch }
            // Sparse long-context fixtures avoid shipping millions of zeros through JSON.
            if let prefix = sample.zeroPrefix {
                guard sample.cache == nil, kv == 1, keys.count == 128, (0..<16384).contains(prefix)
                else { throw CheckError.invalidDispatch }
                keys.insert(contentsOf: repeatElement(0, count: prefix * 128), at: 0)
                values.insert(contentsOf: repeatElement(0, count: prefix * 128), at: 0)
            }
            guard let tokens = UInt32(exactly: keys.count / (Int(kv) * 128)), sample.window != 0
            else { throw CheckError.invalidDispatch }
            let start = tokens - min(tokens, sample.window ?? tokens)
            var layout = SIMD4<UInt32>(kv, start, tokens - start, tokens)
            encoder.setBytes(&heads, length: MemoryLayout<UInt32>.size, index: 4)
            if let step = sample.cache, let cache {
                layout = SIMD4<UInt32>(kv, step.first, step.count, step.capacity)
                encoder.setBuffer(cache.values, offset: 0, index: 5)
            } else {
                guard let buffer = device.makeBuffer(bytes: values, length: values.count * MemoryLayout<Float>.stride,
                                                    options: .storageModeShared) else { throw CheckError.allocation }
                encoder.setBuffer(buffer, offset: 0, index: 5)
            }
            guard let sinkBuffer = device.makeBuffer(bytes: sinks, length: sinks.count * MemoryLayout<Float>.stride,
                                                    options: .storageModeShared) else { throw CheckError.allocation }
            encoder.setBuffer(sinkBuffer, offset: 0, index: 6)
            encoder.setBytes(&layout, length: MemoryLayout.size(ofValue: layout), index: 7)
            var biased: UInt32 = sample.relative == nil ? 0 : 1
            if let states = sample.relative, let profiles = sample.profiles {
                guard states.count == rows * 16, profiles.count == 16384 else { throw CheckError.invalidDispatch }
                for (index, data) in [(8, states), (9, profiles)] {
                    guard let b = device.makeBuffer(bytes: data, length: data.count * 4, options: .storageModeShared)
                    else { throw CheckError.allocation }
                    encoder.setBuffer(b, offset: 0, index: index)
                }
            } else {
                guard sample.relative == nil, sample.profiles == nil else { throw CheckError.invalidDispatch }
                encoder.setBuffer(x, offset: 0, index: 8)
                encoder.setBuffer(x, offset: 0, index: 9)
            }
            encoder.setBytes(&biased, length: 4, index: 10)
            var gated: UInt32 = 0
            encoder.setBuffer(x, offset: 0, index: 11)
            encoder.setBytes(&gated, length: 4, index: 12)
            var fullInkling: UInt32 = biased == 1 && sample.window == nil ? 1 : 0
            encoder.setBytes(&fullInkling, length: 4, index: 13)
            operand = keys
            blocks = (rows + groups - 1) / groups
            outputs = count
        case "gemv", "nvfp4_gemv":
            guard let vector = sample.vector, vector.count == Int(width),
                  var rowCount = UInt32(exactly: rows) else { throw CheckError.invalidDispatch }
            encoder.setBytes(&rowCount, length: MemoryLayout<UInt32>.size, index: 4)
            operand = vector
            blocks = (rows + groups - 1) / groups
            outputs = rows
        case "rms_norm":
            guard var epsilon = sample.epsilon, epsilon > 0,
                  sample.scale == nil || sample.scale?.count == Int(width) else { throw CheckError.invalidDispatch }
            var scaled: UInt32 = sample.scale == nil ? 0 : 1
            encoder.setBytes(&epsilon, length: MemoryLayout<Float>.size, index: 4)
            encoder.setBytes(&scaled, length: MemoryLayout<UInt32>.size, index: 5)
            operand = sample.scale ?? [1]
            blocks = rows
            outputs = count
        default: throw CheckError.invalidDispatch
        }
        guard let w = cache?.keys ?? device.makeBuffer(bytes: operand, length: operand.count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let y = device.makeBuffer(length: outputs * MemoryLayout<Float>.stride, options: .storageModeShared) else { throw CheckError.allocation }
        encoder.setBuffer(x, offset: offset, index: 0)
        encoder.setBuffer(w, offset: 0, index: 1)
        encoder.setBuffer(y, offset: 0, index: 2)
        encoder.setBytes(&width, length: MemoryLayout<UInt32>.size, index: 3)
        encoder.dispatchThreadgroups(MTLSize(width: blocks, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        encoder.endEncoding()
        results.append((y, outputs))
    }
    command.commit()
    command.waitUntilCompleted()
    if let error = command.error { throw error }
    guard command.status == .completed else { throw CheckError.execution }
    var mixtures: [Int: (MTLBuffer, MTLBuffer)] = [:]
    if !pending.isEmpty {
        guard let file, let next = queue.makeCommandBuffer() else { throw CheckError.allocation }
        let experts = try SelectedExperts(library: library)
        for (index, layer, input) in pending {
            guard let idBuffer = routeIDs[index] else { throw CheckError.invalidDispatch }
            let ptr = idBuffer.contents().assumingMemoryBound(to: UInt32.self)
            let ids = Array(UnsafeBufferPointer(start: ptr, count: 8))
            let (rows, output) = try experts.encode(layer, file: file, ids: ids, input: input,
                                                         weights: results[index].0, command: next)
            mixtures[index] = (rows, output)
            if let layer = layers[index] {
                updates[index] = try layer.finish(output, library: library, command: next)
            }
        }
        next.commit()
        next.waitUntilCompleted()
        if let error = next.error { throw error }
        guard next.status == .completed else { throw CheckError.execution }
    }
    if let file {
        FileHandle.standardError.write(Data("Metal bytesNoCopy: \(file.mappedBytes) page-aligned bytes, reused \(file.reusedBytes) logical bytes\n".utf8))
    }
    results.append(contentsOf: embeddings.map { ($0, 2304) })
    return results.enumerated().map { index, result in
        let (buffer, count) = result
        let values = Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: Float.self), count: count))
        guard let idBuffer = routeIDs[index] else { return values }
        let ids = idBuffer.contents().assumingMemoryBound(to: UInt32.self)
        var result = (0..<8).map { Float(ids[$0]) } + values
        if let (rows, output) = mixtures[index] {
            for b in [rows, output] {
                let p = b.contents().assumingMemoryBound(to: Float.self)
                result.append(contentsOf: UnsafeBufferPointer(start: p, count: b.length / 4))
            }
        }
        if let layer = layers[index], let update = updates[index] {
            for b in [layer.running, layer.mixed, layer.normalized, update] {
                result.append(contentsOf: UnsafeBufferPointer(start: b.contents().assumingMemoryBound(to: Float.self), count: 2304))
            }
        }
        return result
    }
}

do {
    let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
    FileHandle.standardOutput.write(try JSONEncoder().encode(run(request)))
} catch {
    FileHandle.standardError.write(Data("Metal test failed: \(error)\n".utf8))
    exit(1)
}

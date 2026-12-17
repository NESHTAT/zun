import Metal

struct PrefixLayer: Decodable {
    let layer: Int
    let queries, filter, mlpFilter, query: [Float]
    let scale, head: [Float]?
    let vocabulary: Vocabulary?
    let inputs: [Request.Projection]
    let gates: [GateLayout]
    let mlpGate: GateLayout?
}

// One position. All residual sources stay on Metal; host selection only
// reads router IDs. No CPU reference activation is supplied to this path.
func inklingPrefix(_ cases: [Request.Sample], library: MTLLibrary,
                   queue: MTLCommandQueue) throws -> [[Float]] {
    let device = queue.device
    guard [6, 18, 30, 42, 48].contains(cases.count), let identity = cases.first?.mapped?.file,
          let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"],
          let token = cases.first?.embedding, let fn = library.makeFunction(name: "inkling_embedding")
    else { throw CheckError.invalidDispatch }
    let file = try MappedWeights(path: path, expected: identity, device: device)
    let int8 = try Int8Projection(device: device, library: library)
    let experts = try SelectedExperts(library: library)
    func begin() throws -> MTLCommandBuffer {
        guard let c = queue.makeCommandBuffer() else { throw CheckError.allocation }
        return c
    }
    func finish(_ c: MTLCommandBuffer) throws {
        c.commit()
        c.waitUntilCompleted()
        if let error = c.error { throw error }
        guard c.status == .completed else { throw CheckError.execution }
    }
    func upload(_ data: [Float], count: Int = 2304) throws -> MTLBuffer {
        guard data.count == count, let b = device.makeBuffer(bytes: data, length: count * 4, options: .storageModeShared)
        else { throw CheckError.invalidDispatch }
        return b
    }
    var command = try begin()
    let original = try token.encode(file: file, pipeline: device.makeComputePipelineState(function: fn), command: command)
    func project(_ p: Request.Projection, _ x: MTLBuffer, rows: Int, inverse: Bool,
                 localKV: (MTLBuffer, MTLBuffer)? = nil) throws -> MTLBuffer {
        guard p.file == identity, p.rows == rows, let signs = p.signs,
              (p.outputSigns != nil) == inverse else { throw CheckError.invalidDispatch }
        let n = rows * x.length / 4
        let out = try p.outputSigns.map { try file.cachedView(start: $0, count: rows * 4) }
        return try int8.encode(command: command, input: x, rows: rows,
            codes: file.cachedView(start: p.packed, count: n),
            scales: file.cachedView(start: p.scales, count: n / 32),
            signs: file.cachedView(start: signs, count: x.length), outputSigns: out, localKV: localKV)
    }
    var blocks = [original]
    func read(_ query: [Float]) throws -> MTLBuffer {
        let y = try layerRow(device)
        guard (2...5).contains(blocks.count) else { throw CheckError.invalidDispatch }
        let pass: MTLComputeCommandEncoder
        if blocks.count == 2 {
            pass = try layerPass("inkling_first_read", library, command, blocks + [upload(query), y])
        } else {
            var count = UInt32(blocks.count)
            let padding = Array(repeating: original, count: 5 - blocks.count)
            pass = try layerPass("inkling_block_read", library, command, blocks + padding + [upload(query), y])
            pass.setBytes(&count, length: 4, index: 7)
        }
        pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        pass.endEncoding()
        return y
    }
    func update(_ running: MTLBuffer?, _ x: MTLBuffer, _ filter: [Float]) throws -> MTLBuffer {
        let conv = try OutputConv(upload(filter, count: 9216))
        let y = try conv.step(x, at: 0, library: library, command: command)
        guard let running else { return y }
        let dst = try layerRow(device)
        let pass = try layerPass("inkling_first_write", library, command, [running, y, dst])
        pass.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        pass.endEncoding()
        return dst
    }
    var checks: [([UInt32], MTLBuffer, MTLBuffer)] = []
    var previous: [MTLBuffer] = []
    for (i, sample) in cases.enumerated() {
        let id = i >= 42 ? i - 24 : (i < 18 ? i : 6 + (i - 6) % 12)
        if i == 42 { previous.removeAll() }
        if id == 6 && i >= 18 {
            guard blocks.count == 4 else { throw CheckError.invalidDispatch }
            previous = Array(blocks.suffix(2))
            blocks.removeLast(2)
        }
        let rows = i % 6 == 5 ? [6552, 1056, 1056] : [8600]
        guard let layer = sample.prefix, layer.layer == id, layer.inputs.count == rows.count,
              layer.gates.count == (previous.isEmpty ? 0 : 3),
              (layer.mlpGate == nil) == previous.isEmpty,
              layer.queries.count == (i == 0 ? 0 : rows.count * 2304),
              let output = sample.mapped, let block = sample.block, block.stack == 0,
              block.position == 0, block.stride == 1, block.step.capacity == 1,
              let router = sample.router, router.file == identity, (router.signs != nil) == (id >= 20),
              (layer.scale != nil) == (id < 20), (layer.head != nil) == (i == 47),
              let layout = router.experts else { throw CheckError.invalidDispatch }
        var inputs: [(MTLBuffer, Int)] = []
        func gatedInput(_ x: MTLBuffer, _ slot: Int) throws -> MTLBuffer {
            let y = try layer.gates[slot].encode(file, library, command, input: x, previous: previous)
            return try layerNorm(y, scale: nil, library: library, command: command)
        }
        for (j, p) in layer.inputs.enumerated() {
            let x: MTLBuffer
            if i != 0 {
                x = try read(Array(layer.queries[(j * 2304)..<((j + 1) * 2304)]))
            } else { x = original }
            let normalized = previous.isEmpty
                ? try layerNorm(x, scale: nil, library: library, command: command)
                : try gatedInput(x, j)
            var kv: (MTLBuffer, MTLBuffer)?
            if !previous.isEmpty && rows.count == 1 {
                kv = try (gatedInput(x, 1), gatedInput(x, 2))
            }
            inputs.append((try project(p, normalized, rows: rows[j], inverse: j != 0, localKV: kv), rows[j]))
        }
        let state = try SequenceState(block, device: device)
        let (_, gated) = try sequenceAttention(block, state: state, results: inputs, library: library, command: command)
        let attention = try project(output, gated, rows: 2304, inverse: true)
        let starts = i % 6 == 0
        let mid = try update(starts ? nil : blocks.last, attention, layer.filter)
        if starts { blocks.append(mid) } else { blocks[blocks.count - 1] = mid }
        var mlpInput = try read(layer.query)
        if let gate = layer.mlpGate {
            mlpInput = try gate.encode(file, library, command, input: mlpInput, previous: previous)
        }
        let normalized = try layerNorm(mlpInput, scale: layer.scale.map { try upload($0) }, library: library, command: command)
        let signs = try router.signs.map { try file.cachedView(start: $0, count: 9216) }
        let matrix = try file.cachedView(start: router.matrix, count: 128 * 2304 * 2)
        let bias = try file.cachedView(start: router.bias, count: 512)
        guard let ids = device.makeBuffer(length: 32, options: .storageModeShared),
              let weights = device.makeBuffer(length: 32, options: .storageModeShared)
        else { throw CheckError.allocation }
        let pass = try layerPass("inkling_router", library, command, [])
        pass.setBuffer(matrix.buffer, offset: matrix.offset, index: 0)
        pass.setBuffer(normalized, offset: 0, index: 1)
        pass.setBuffer(weights, offset: 0, index: 2)
        pass.setBuffer(bias.buffer, offset: bias.offset, index: 3)
        pass.setBuffer(signs?.buffer ?? normalized, offset: signs?.offset ?? 0, index: 4)
        var rotate: UInt32 = signs == nil ? 0 : 1
        pass.setBytes(&rotate, length: 4, index: 5)
        pass.setBuffer(ids, offset: 0, index: 6)
        pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        pass.endEncoding()
        try finish(command)
        let selected = Array(UnsafeBufferPointer(start: ids.contents().assumingMemoryBound(to: UInt32.self), count: 8))
        command = try begin()
        let (_, mixture) = try experts.encode(layout, file: file, ids: selected, input: normalized,
                                              weights: weights, command: command)
        let next = try update(mid, mixture, layer.mlpFilter)
        checks.append((selected, weights, next))
        blocks[blocks.count - 1] = next
    }
    let output = try cases.last?.prefix?.head.map { query in
        try layerNorm(read(query), scale: nil, library: library, command: command)
    }
    let prediction = try cases.last?.prefix?.vocabulary.map { layout in
        guard let output else { throw CheckError.invalidDispatch }
        return try layout.encode(input: output, file: file, projection: int8, library: library, command: command)
    }
    try finish(command)
    FileHandle.standardError.write(Data("Prefix bytesNoCopy: \(file.mappedBytes) page-aligned bytes\n".utf8))
    var results = checks.map { ids, weights, row in
        var values = ids.map { Float($0) }
        for b in [weights, row] {
            values.append(contentsOf: UnsafeBufferPointer(start: b.contents().assumingMemoryBound(to: Float.self), count: b.length / 4))
        }
        return values
    }
    if let output {
        results.append(Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: Float.self), count: 2304)))
    }
    if let (scores, token) = prediction {
        results.append(Array(UnsafeBufferPointer(start: scores.contents().assumingMemoryBound(to: Float.self), count: 200058)))
        results.append([Float(token.contents().load(as: UInt32.self))])
    }
    return results
}

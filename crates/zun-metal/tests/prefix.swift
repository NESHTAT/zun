import Metal

struct PrefixLayer: Decodable {
    let layer: Int
    let queries, filter, mlpFilter, query, scale: [Float]
    let inputs: [Request.Projection]
}

// One position. Both residual sources stay on Metal; host selection only
// reads router IDs. No CPU reference activation is supplied to this path.
func inklingPrefix(_ cases: [Request.Sample], library: MTLLibrary,
                   queue: MTLCommandQueue) throws -> [[Float]] {
    let device = queue.device
    guard cases.count == 6, let identity = cases.first?.mapped?.file,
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
    func project(_ p: Request.Projection, _ x: MTLBuffer, rows: Int, inverse: Bool) throws -> MTLBuffer {
        guard p.file == identity, p.rows == rows, let signs = p.signs,
              (p.outputSigns != nil) == inverse else { throw CheckError.invalidDispatch }
        let n = rows * x.length / 4
        let out = try p.outputSigns.map { try file.cachedView(start: $0, count: rows * 4) }
        return try int8.encode(command: command, input: x, rows: rows,
            codes: file.cachedView(start: p.packed, count: n),
            scales: file.cachedView(start: p.scales, count: n / 32),
            signs: file.cachedView(start: signs, count: x.length), outputSigns: out)
    }
    func read(_ running: MTLBuffer, _ query: [Float]) throws -> MTLBuffer {
        let y = try layerRow(device)
        let pass = try layerPass("inkling_first_read", library, command, [original, running, upload(query), y])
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
    var running: MTLBuffer?
    var checks: [([UInt32], MTLBuffer, MTLBuffer)] = []
    for (i, sample) in cases.enumerated() {
        let rows = i == 5 ? [6552, 1056, 1056] : [8600]
        guard let layer = sample.prefix, layer.layer == i, layer.inputs.count == rows.count,
              layer.queries.count == (i == 0 ? 0 : rows.count * 2304),
              let output = sample.mapped, let block = sample.block, block.stack == 0,
              block.position == 0, block.stride == 1, block.step.capacity == 1,
              let router = sample.router, router.file == identity, router.signs == nil,
              let layout = router.experts else { throw CheckError.invalidDispatch }
        var inputs: [(MTLBuffer, Int)] = []
        for (j, p) in layer.inputs.enumerated() {
            let x: MTLBuffer
            if let running {
                x = try read(running, Array(layer.queries[(j * 2304)..<((j + 1) * 2304)]))
            } else { x = original }
            let normalized = try layerNorm(x, scale: nil, library: library, command: command)
            inputs.append((try project(p, normalized, rows: rows[j], inverse: j != 0), rows[j]))
        }
        let state = try SequenceState(block, device: device)
        let (_, gated) = try sequenceAttention(block, state: state, results: inputs, library: library, command: command)
        let attention = try project(output, gated, rows: 2304, inverse: true)
        let mid = try update(running, attention, layer.filter)
        let normalized = try layerNorm(read(mid, layer.query), scale: upload(layer.scale), library: library, command: command)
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
        pass.setBuffer(normalized, offset: 0, index: 4)
        var rotate: UInt32 = 0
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
        running = next
    }
    try finish(command)
    FileHandle.standardError.write(Data("Prefix bytesNoCopy: \(file.mappedBytes) page-aligned bytes\n".utf8))
    return checks.map { ids, weights, row in
        var values = ids.map { Float($0) }
        for b in [weights, row] {
            values.append(contentsOf: UnsafeBufferPointer(start: b.contents().assumingMemoryBound(to: Float.self), count: b.length / 4))
        }
        return values
    }
}

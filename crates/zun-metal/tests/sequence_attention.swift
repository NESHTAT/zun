import Metal

final class SequenceState {
    let cache: MetalKV
    let history: [MTLBuffer]
    let convolved: [MTLBuffer]
    let filters: [MTLBuffer]
    let profiles: MTLBuffer
    var position: UInt32 = 0
    var pipelines: [String: MTLComputePipelineState] = [:]

    init(_ block: Request.Block, device: MTLDevice) throws {
        guard let k = block.keyFilter, k.count == 4096,
              let v = block.valueFilter, v.count == 4096,
              let p = block.profiles, p.count == 16384 else { throw CheckError.invalidDispatch }
        func upload(_ data: [Float]) throws -> MTLBuffer {
            guard let b = device.makeBuffer(bytes: data, length: data.count * 4, options: .storageModeShared)
            else { throw CheckError.allocation }
            return b
        }
        filters = try [upload(k), upload(v)]
        profiles = try upload(p)
        func pair(rows: Int) throws -> [MTLBuffer] {
            try (0..<2).map { _ in
                guard let buffer = device.makeBuffer(length: rows * 4096, options: .storageModePrivate)
                else { throw CheckError.allocation }
                return buffer
            }
        }
        history = try pair(rows: 3)
        convolved = try pair(rows: 1)
        cache = try MetalKV(device: device, groups: 8, capacity: block.step.capacity, budget: 16 << 20)
    }
}

func sequenceAttention(_ block: Request.Block, state: SequenceState, results: [(MTLBuffer, Int)],
                    library: MTLLibrary, command: MTLCommandBuffer) throws -> (MTLBuffer, MTLBuffer) {
    let device = command.device
    let index = block.stack
    guard results.indices.contains(index), block.position == state.position, block.position < UInt32.max
    else { throw CheckError.invalidDispatch }
    let (stack, count) = results[index]
    let full = count == 6552
    guard count == 8600 || (full && block.stride > 0 && block.stride <= (results.count - index - 1) / 2 &&
        results[index + block.stride].1 == 1056 && results[index + 2 * block.stride].1 == 1056)
    else { throw CheckError.invalidDispatch }

    func pass(_ name: String) throws -> MTLComputeCommandEncoder {
        if state.pipelines[name] == nil {
            guard let fn = library.makeFunction(name: name) else { throw CheckError.invalidDispatch }
            state.pipelines[name] = try device.makeComputePipelineState(function: fn)
        }
        guard let pipeline = state.pipelines[name], pipeline.threadExecutionWidth == 32,
              let e = command.makeComputeCommandEncoder()
        else { throw CheckError.invalidDispatch }
        e.setComputePipelineState(pipeline)
        return e
    }
    func finish(_ e: MTLComputeCommandEncoder, _ groups: Int) {
        e.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        e.endEncoding()
    }
    func convolve(_ n: Int) throws -> MTLBuffer {
        let source = full ? results[index + (1 + n) * block.stride].0 : stack
        let offset = full ? 0 : 6552 + n * 1024
        let dst = state.convolved[n]
        var position = block.position
        var dynamicFilter: UInt32 = full ? 1 : 0
        let e = try pass("conv4_step")
        e.setBuffer(source, offset: offset * 4, index: 0)
        e.setBuffer(state.filters[n], offset: 0, index: 1)
        e.setBuffer(dst, offset: 0, index: 2)
        e.setBuffer(state.history[n], offset: 0, index: 3)
        e.setBytes(&position, length: 4, index: 4)
        e.setBuffer(source, offset: full ? 4096 : 0, index: 5)
        e.setBytes(&dynamicFilter, length: 4, index: 6)
        finish(e, 32)
        return dst
    }
    let key = try convolve(0)
    let value = try convolve(1)
    guard let prepared = device.makeBuffer(length: 5120 * 4, options: .storageModeShared),
          let gated = device.makeBuffer(length: 3072 * 4, options: .storageModeShared)
    else { throw CheckError.allocation }
    let norm = try pass("inkling_heads")
    for (i, b) in [stack, key, value, prepared].enumerated() {
        norm.setBuffer(b, offset: 0, index: i)
    }
    finish(norm, 40)

    let step = block.step
    try state.cache.append(step, key: prepared, value: prepared, command: command,
                           keyOffset: 3072 * 4, valueOffset: 4096 * 4)
    var heads: UInt32 = 24
    var layout = SIMD4<UInt32>(8, step.first, step.count, step.capacity)
    var enabled: UInt32 = 1
    let e = try pass("attention")
    e.setBuffer(prepared, offset: 0, index: 0)
    e.setBuffer(state.cache.keys, offset: 0, index: 1)
    e.setBuffer(gated, offset: 0, index: 2)
    e.setBytes(&heads, length: 4, index: 4)
    e.setBuffer(state.cache.values, offset: 0, index: 5)
    e.setBuffer(stack, offset: 6528 * 4, index: 6)
    e.setBytes(&layout, length: 16, index: 7)
    e.setBuffer(stack, offset: 6144 * 4, index: 8)
    e.setBuffer(state.profiles, offset: 0, index: 9)
    e.setBytes(&enabled, length: 4, index: 10)
    e.setBuffer(stack, offset: 3072 * 4, index: 11)
    e.setBytes(&enabled, length: 4, index: 12)
    var fullInkling: UInt32 = full ? 1 : 0
    e.setBytes(&fullInkling, length: 4, index: 13)
    finish(e, 24)
    state.position += 1
    return (prepared, gated)
}

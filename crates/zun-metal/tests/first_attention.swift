import Metal

/// First position only. All offsets below are in FP32 elements.
func firstAttention(_ block: Request.Block, results: [(MTLBuffer, Int)],
                    library: MTLLibrary, command: MTLCommandBuffer) throws -> (MTLBuffer, MTLBuffer) {
    let device = command.device
    let index = block.stack
    guard results.indices.contains(index), block.keyFilter.count == 4096,
          block.valueFilter.count == 4096, block.profiles.count == 16384
    else { throw CheckError.invalidDispatch }
    let (stack, count) = results[index]
    let full = count == 6552
    guard count == 8600 || (full && results.count >= index + 3 &&
        results[index + 1].1 == 1056 && results[index + 2].1 == 1056)
    else { throw CheckError.invalidDispatch }

    func upload(_ data: [Float]) throws -> MTLBuffer {
        guard let b = device.makeBuffer(bytes: data, length: data.count * 4, options: .storageModeShared)
        else { throw CheckError.allocation }
        return b
    }
    func pass(_ name: String) throws -> MTLComputeCommandEncoder {
        guard let fn = library.makeFunction(name: name) else { throw CheckError.invalidDispatch }
        let state = try device.makeComputePipelineState(function: fn)
        guard state.threadExecutionWidth == 32, let e = command.makeComputeCommandEncoder()
        else { throw CheckError.invalidDispatch }
        e.setComputePipelineState(state)
        return e
    }
    func finish(_ e: MTLComputeCommandEncoder, _ groups: Int) {
        e.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        e.endEncoding()
    }
    func convolve(_ n: Int, _ weights: [Float]) throws -> MTLBuffer {
        let source = full ? results[index + 1 + n].0 : stack
        let offset = full ? 0 : 6552 + n * 1024
        let filter = try upload(weights)
        guard let dst = device.makeBuffer(length: 4096, options: .storageModePrivate)
        else { throw CheckError.allocation }
        var width: UInt32 = 1024
        var dynamicFilter: UInt32 = full ? 1 : 0
        let e = try pass("conv4")
        e.setBuffer(source, offset: offset * 4, index: 0)
        e.setBuffer(filter, offset: 0, index: 1)
        e.setBuffer(dst, offset: 0, index: 2)
        e.setBytes(&width, length: 4, index: 3)
        e.setBytes(&width, length: 4, index: 4)
        e.setBuffer(source, offset: full ? 4096 : 0, index: 5)
        e.setBytes(&dynamicFilter, length: 4, index: 6)
        finish(e, 32)
        return dst
    }
    let key = try convolve(0, block.keyFilter)
    let value = try convolve(1, block.valueFilter)
    guard let prepared = device.makeBuffer(length: 5120 * 4, options: .storageModeShared),
          let gated = device.makeBuffer(length: 3072 * 4, options: .storageModeShared)
    else { throw CheckError.allocation }
    let norm = try pass("inkling_heads")
    for (i, b) in [stack, key, value, prepared].enumerated() {
        norm.setBuffer(b, offset: 0, index: i)
    }
    finish(norm, 40)

    let profiles = try upload(block.profiles)
    var heads: UInt32 = 24
    var layout = SIMD4<UInt32>(8, 0, 1, 1)
    var enabled: UInt32 = 1
    let e = try pass("attention")
    e.setBuffer(prepared, offset: 0, index: 0)
    e.setBuffer(prepared, offset: 3072 * 4, index: 1)
    e.setBuffer(gated, offset: 0, index: 2)
    e.setBytes(&heads, length: 4, index: 4)
    e.setBuffer(prepared, offset: 4096 * 4, index: 5)
    e.setBuffer(stack, offset: 6528 * 4, index: 6)
    e.setBytes(&layout, length: 16, index: 7)
    e.setBuffer(stack, offset: 6144 * 4, index: 8)
    e.setBuffer(profiles, offset: 0, index: 9)
    e.setBytes(&enabled, length: 4, index: 10)
    e.setBuffer(stack, offset: 3072 * 4, index: 11)
    e.setBytes(&enabled, length: 4, index: 12)
    finish(e, 24)
    return (prepared, gated)
}

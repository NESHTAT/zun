import Metal

struct Vocabulary: Decodable {
    let positions, signs8, codes8, scales8, signs4, codes4, scales4, zeros4: Int

    func encode(input: MTLBuffer, file: MappedWeights, projection: Int8Projection,
                library: MTLLibrary, command: MTLCommandBuffer) throws -> (MTLBuffer, MTLBuffer) {
        let count = 200058
        let device = command.device
        guard input.length == 9216,
              let scores = device.makeBuffer(length: count * 4, options: .storageModeShared),
              let token = device.makeBuffer(length: 4, options: .storageModeShared)
        else { throw Int8Projection.Failure.allocation }
        let map = try file.cachedView(start: positions, count: count * 4)
        let high = try projection.encode(command: command, input: input, rows: 9984,
            codes: file.cachedView(start: codes8, count: 9984 * 2304),
            scales: file.cachedView(start: scales8, count: 36 * 9984 * 2),
            signs: file.cachedView(start: signs8, count: 9216), outputSigns: nil, wideInput: true)
        let low = try projection.encode(command: command, input: input, rows: 190074,
            codes: file.cachedView(start: codes4, count: 190074 * 1152),
            scales: file.cachedView(start: scales4, count: 36 * 190076 * 2),
            signs: file.cachedView(start: signs4, count: 9216), outputSigns: nil,
            zeros: file.cachedView(start: zeros4, count: 36 * 95038), scaleStride: 190076)
        func dispatch(_ name: String, _ groups: Int, _ buffers: [(MTLBuffer, Int)]) throws {
            guard let fn = library.makeFunction(name: name) else { throw Int8Projection.Failure.unsupported }
            let pipeline = try device.makeComputePipelineState(function: fn)
            guard pipeline.threadExecutionWidth == 32, pipeline.maxTotalThreadsPerThreadgroup >= 256,
                  let pass = command.makeComputeCommandEncoder() else { throw Int8Projection.Failure.unsupported }
            pass.setComputePipelineState(pipeline)
            for (i, binding) in buffers.enumerated() {
                pass.setBuffer(binding.0, offset: binding.1, index: i)
            }
            pass.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                                      threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            pass.endEncoding()
        }
        try dispatch("inkling_logits", (count + 255) / 256, [(high, 0), (low, 0), (map.buffer, map.offset), (scores, 0)])
        try dispatch("inkling_greedy", 1, [(scores, 0), (token, 0)])
        return (scores, token)
    }
}

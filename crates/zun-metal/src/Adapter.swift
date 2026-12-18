import Metal

struct AdapterData: Decodable {
    let scale: Float
    let values: [Float]
    static let stride = 2 * (3072 + 2304)
    enum Failure: Error { case layout, device }

    func validate() throws {
        guard scale > 0, scale <= 1, values.count == 20 * Self.stride,
              values.allSatisfy({ $0.isFinite && abs($0) <= 1 })
        else { throw Failure.layout }
    }
}

struct Adapter {
    let pipeline: MTLComputePipelineState
    let weights: MTLBuffer
    let scale: Float

    init(_ data: AdapterData, library: PipelineCache) throws {
        try data.validate()
        pipeline = try library.pipeline("inkling_lora2")
        guard pipeline.threadExecutionWidth == 32, pipeline.maxTotalThreadsPerThreadgroup >= 256,
              let buffer = pipeline.device.makeBuffer(bytes: data.values, length: data.values.count * 4,
                                                      options: .storageModeShared)
        else { throw AdapterData.Failure.device }
        weights = buffer
        scale = data.scale
    }

    func apply(layer: Int, input: MTLBuffer, output: MTLBuffer, command: MTLCommandBuffer) throws {
        guard layer >= 4 else { return }
        guard layer < 24, input.length == 3072 * 4, output.length == 2304 * 4,
              let pass = command.makeComputeCommandEncoder() else { throw AdapterData.Failure.layout }
        var gain = scale
        pass.setComputePipelineState(pipeline)
        pass.setBuffer(weights, offset: (layer - 4) * AdapterData.stride * 4, index: 0)
        pass.setBuffer(input, offset: 0, index: 1)
        pass.setBuffer(output, offset: 0, index: 2)
        pass.setBytes(&gain, length: 4, index: 3)
        pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        pass.endEncoding()
    }
}

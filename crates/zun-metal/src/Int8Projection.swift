import Metal

/// Optional output rotation shares the command buffer with the input and GEMV passes.
struct Int8Projection {
    enum Failure: Error { case unsupported, invalidShape, allocation }
    let transform: MTLComputePipelineState
    let projection: MTLComputePipelineState

    init(device: MTLDevice, library: MTLLibrary) throws {
        guard let h = library.makeFunction(name: "hadamard32"),
              let p = library.makeFunction(name: "int8_gemv") else { throw Failure.unsupported }
        transform = try device.makeComputePipelineState(function: h)
        projection = try device.makeComputePipelineState(function: p)
        guard transform.threadExecutionWidth == 32, projection.threadExecutionWidth == 32,
              projection.maxTotalThreadsPerThreadgroup >= 128 else { throw Failure.unsupported }
    }

    func encode(command: MTLCommandBuffer, input: MTLBuffer, rows: Int,
                codes: MappedWeights.View, scales: MappedWeights.View,
                signs: MappedWeights.View, outputSigns: MappedWeights.View?) throws -> MTLBuffer {
        guard input.length > 0, input.length % (64 * 4) == 0,
              var width = UInt32(exactly: input.length / 4),
              var count = UInt32(exactly: rows), count > 0,
              signs.count == input.length, rows <= Int.max / Int(width),
              codes.count == rows * Int(width), scales.count == codes.count / 32
        else { throw Failure.invalidShape }
        if let outputSigns, rows % 32 != 0 || outputSigns.count != rows * 4 { throw Failure.invalidShape }
        func rotate(_ source: MTLBuffer, _ polarity: MappedWeights.View, inverse: Bool) throws -> MTLBuffer {
            var mode: UInt32 = inverse ? 1 : 0
            guard let result = command.device.makeBuffer(length: source.length,
                    options: inverse ? .storageModeShared : .storageModePrivate),
                  let pass = command.makeComputeCommandEncoder() else { throw Failure.allocation }
            pass.setComputePipelineState(transform)
            pass.setBuffer(source, offset: 0, index: 0)
            pass.setBuffer(polarity.buffer, offset: polarity.offset, index: 1)
            pass.setBuffer(result, offset: 0, index: 2)
            pass.setBytes(&mode, length: 4, index: 3)
            pass.dispatchThreadgroups(MTLSize(width: source.length / 128, height: 1, depth: 1),
                                      threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            pass.endEncoding()
            return result
        }
        let temp = try rotate(input, signs, inverse: false)
        guard let output = command.device.makeBuffer(length: rows * 4,
                options: outputSigns == nil ? .storageModeShared : .storageModePrivate),
              let second = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        second.setComputePipelineState(projection)
        second.setBuffer(codes.buffer, offset: codes.offset, index: 0)
        second.setBuffer(temp, offset: 0, index: 1)
        second.setBuffer(output, offset: 0, index: 2)
        second.setBytes(&width, length: 4, index: 3)
        second.setBytes(&count, length: 4, index: 4)
        second.setBuffer(scales.buffer, offset: scales.offset, index: 5)
        second.dispatchThreadgroups(MTLSize(width: (rows + 3) / 4, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        second.endEncoding()
        if let outputSigns { return try rotate(output, outputSigns, inverse: true) }
        return output
    }
}

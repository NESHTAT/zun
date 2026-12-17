import Metal

/// Two passes in one command buffer; the transformed input stays on the GPU.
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
                signs: MappedWeights.View) throws -> MTLBuffer {
        guard input.length > 0, input.length % (64 * 4) == 0,
              var width = UInt32(exactly: input.length / 4),
              var count = UInt32(exactly: rows), count > 0,
              signs.count == input.length, rows <= Int.max / Int(width),
              codes.count == rows * Int(width), scales.count == codes.count / 32
        else { throw Failure.invalidShape }
        guard let temp = command.device.makeBuffer(length: input.length, options: .storageModePrivate),
              let output = command.device.makeBuffer(length: rows * 4, options: .storageModeShared),
              let first = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        first.setComputePipelineState(transform)
        first.setBuffer(input, offset: 0, index: 0)
        first.setBuffer(signs.buffer, offset: signs.offset, index: 1)
        first.setBuffer(temp, offset: 0, index: 2)
        first.dispatchThreadgroups(MTLSize(width: Int(width) / 32, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        first.endEncoding()
        guard let second = command.makeComputeCommandEncoder() else { throw Failure.allocation }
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
        return output
    }
}

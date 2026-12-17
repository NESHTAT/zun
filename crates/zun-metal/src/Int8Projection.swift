import Metal

/// Optional output rotation shares the command buffer with the input and GEMV passes.
struct Int8Projection {
    enum Failure: Error { case unsupported, invalidShape, allocation }
    let transform: MTLComputePipelineState
    let projection: MTLComputePipelineState
    let affine: MTLComputePipelineState

    init(device: MTLDevice, library: MTLLibrary) throws {
        guard let h = library.makeFunction(name: "hadamard32"),
              let a = library.makeFunction(name: "int4_gemv"),
              let p = library.makeFunction(name: "int8_gemv") else { throw Failure.unsupported }
        affine = try device.makeComputePipelineState(function: a)
        transform = try device.makeComputePipelineState(function: h)
        projection = try device.makeComputePipelineState(function: p)
        guard transform.threadExecutionWidth == 32, projection.threadExecutionWidth == 32,
               affine.threadExecutionWidth == 32, affine.maxTotalThreadsPerThreadgroup >= 128,
               projection.maxTotalThreadsPerThreadgroup >= 128 else { throw Failure.unsupported }
    }

    func encode(command: MTLCommandBuffer, input: MTLBuffer, rows: Int,
                codes: MappedWeights.View, scales: MappedWeights.View,
                signs: MappedWeights.View, outputSigns: MappedWeights.View?,
                zeros: MappedWeights.View? = nil, inputOffset: Int = 0,
                destination: MTLBuffer? = nil, outputOffset: Int = 0) throws -> MTLBuffer {
        guard signs.count > 0, signs.count % (64 * 4) == 0,
              inputOffset >= 0, inputOffset % 4 == 0, inputOffset <= input.length - signs.count,
              var width = UInt32(exactly: signs.count / 4),
              var count = UInt32(exactly: rows), count > 0,
              rows <= Int.max / Int(width),
              codes.count == rows * Int(width) / (zeros == nil ? 1 : 2),
              scales.count == rows * Int(width) / 32
        else { throw Failure.invalidShape }
        if let zeros, rows % 2 != 0 || zeros.count != scales.count / 4 { throw Failure.invalidShape }
        if let destination {
            guard outputSigns != nil, outputOffset >= 0, outputOffset % 4 == 0,
                  outputOffset <= destination.length - rows * 4 else { throw Failure.invalidShape }
        } else if outputOffset != 0 { throw Failure.invalidShape }
        if let outputSigns, rows % 32 != 0 || outputSigns.count != rows * 4 { throw Failure.invalidShape }
        func rotate(_ source: MTLBuffer, _ polarity: MappedWeights.View, inverse: Bool) throws -> MTLBuffer {
            var mode: UInt32 = inverse ? 1 : 0
            guard let result = (inverse ? destination : nil) ?? command.device.makeBuffer(length: polarity.count,
                    options: inverse ? .storageModeShared : .storageModePrivate),
                  let pass = command.makeComputeCommandEncoder() else { throw Failure.allocation }
            pass.setComputePipelineState(transform)
            pass.setBuffer(source, offset: inverse ? 0 : inputOffset, index: 0)
            pass.setBuffer(polarity.buffer, offset: polarity.offset, index: 1)
            pass.setBuffer(result, offset: inverse ? outputOffset : 0, index: 2)
            pass.setBytes(&mode, length: 4, index: 3)
            pass.dispatchThreadgroups(MTLSize(width: polarity.count / 128, height: 1, depth: 1),
                                      threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            pass.endEncoding()
            return result
        }
        let temp = try rotate(input, signs, inverse: false)
        guard let output = command.device.makeBuffer(length: rows * 4,
                options: outputSigns == nil ? .storageModeShared : .storageModePrivate),
              let second = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        second.setComputePipelineState(zeros == nil ? projection : affine)
        if let zeros { second.setBuffer(zeros.buffer, offset: zeros.offset, index: 6) }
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

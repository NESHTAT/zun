import Metal

/// Optional output rotation shares the command buffer with the input and GEMV passes.
struct Int8Projection {
    enum Failure: Error { case unsupported, invalidShape, allocation }
    let transform: MTLComputePipelineState
    let wide: MTLComputePipelineState
    let projection: MTLComputePipelineState
    let affine: MTLComputePipelineState

    init(device: MTLDevice, library: MTLLibrary) throws {
        guard let h = library.makeFunction(name: "hadamard32"),
              let w = library.makeFunction(name: "hadamard128_input"),
              let a = library.makeFunction(name: "int4_gemv"),
              let p = library.makeFunction(name: "int8_gemv") else { throw Failure.unsupported }
        affine = try device.makeComputePipelineState(function: a)
        transform = try device.makeComputePipelineState(function: h)
        wide = try device.makeComputePipelineState(function: w)
        projection = try device.makeComputePipelineState(function: p)
        guard wide.threadExecutionWidth == 32, transform.threadExecutionWidth == 32, projection.threadExecutionWidth == 32,
               affine.threadExecutionWidth == 32, affine.maxTotalThreadsPerThreadgroup >= 128,
               projection.maxTotalThreadsPerThreadgroup >= 128 else { throw Failure.unsupported }
    }

    func encode(command: MTLCommandBuffer, input: MTLBuffer, rows: Int,
                codes: MappedWeights.View, scales: MappedWeights.View,
                signs: MappedWeights.View, outputSigns: MappedWeights.View?,
                zeros: MappedWeights.View? = nil, inputOffset: Int = 0,
                destination: MTLBuffer? = nil, outputOffset: Int = 0,
                localKV: (MTLBuffer, MTLBuffer)? = nil, wideInput: Bool = false,
                scaleStride: Int? = nil) throws -> MTLBuffer {
        let stride = scaleStride ?? rows
        guard signs.count > 0, signs.count % (64 * 4) == 0,
              inputOffset >= 0, inputOffset % 4 == 0, inputOffset <= input.length - signs.count,
              var width = UInt32(exactly: signs.count / 4),
              var count = UInt32(exactly: rows), count > 0,
              rows <= Int.max / Int(width),
              codes.count == rows * Int(width) / (zeros == nil ? 1 : 2),
              stride >= rows, stride <= Int.max / Int(width), var pitch = UInt32(exactly: stride),
              (zeros != nil || stride == rows), scales.count == stride * Int(width) / 32,
              !wideInput || (width % 128 == 0 && localKV == nil)
        else { throw Failure.invalidShape }
        if let zeros, stride % 2 != 0 || zeros.count != scales.count / 4 { throw Failure.invalidShape }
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
            let useWide = wideInput && !inverse
            pass.setComputePipelineState(useWide ? wide : transform)
            pass.setBuffer(source, offset: inverse ? 0 : inputOffset, index: 0)
            pass.setBuffer(polarity.buffer, offset: polarity.offset, index: 1)
            pass.setBuffer(result, offset: inverse ? outputOffset : 0, index: 2)
            if !useWide { pass.setBytes(&mode, length: 4, index: 3) }
            pass.dispatchThreadgroups(MTLSize(width: polarity.count / (useWide ? 512 : 128), height: 1, depth: 1),
                                      threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            pass.endEncoding()
            return result
        }
        var inputs = [try rotate(input, signs, inverse: false)]
        if let (k,v) = localKV {
            guard rows == 8600, width == 2304, zeros == nil, outputSigns == nil,
                  inputOffset == 0, k.length == signs.count, v.length == signs.count
            else { throw Failure.invalidShape }
            inputs.append(try rotate(k, signs, inverse: false))
            inputs.append(try rotate(v, signs, inverse: false))
        }
        guard let output = command.device.makeBuffer(length: rows * 4,
                options: outputSigns == nil ? .storageModeShared : .storageModePrivate),
              let second = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        second.setComputePipelineState(zeros == nil ? projection : affine)
        if let zeros {
            second.setBuffer(zeros.buffer, offset: zeros.offset, index: 6)
            second.setBytes(&pitch, length: 4, index: 7)
        }
        second.setBytes(&width, length: 4, index: 3)
        second.setBytes(&count, length: 4, index: 4)
        // The three local ranges are multiples of four rows. Offset each
        // binding but retain the full group-major stride for BF16 scales.
        var start = 0
        let sizes = localKV == nil ? [rows] : [6552, 1024, 1024]
        for (src, size) in zip(inputs, sizes) {
            second.setBuffer(codes.buffer, offset: codes.offset + start * Int(width), index: 0)
            second.setBuffer(src, offset: 0, index: 1)
            second.setBuffer(output, offset: start * 4, index: 2)
            second.setBuffer(scales.buffer, offset: scales.offset + start * 2, index: 5)
            second.dispatchThreadgroups(MTLSize(width: (size + 3) / 4, height: 1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            start += size
        }
        second.endEncoding()
        if let outputSigns { return try rotate(output, outputSigns, inverse: true) }
        return output
    }
}

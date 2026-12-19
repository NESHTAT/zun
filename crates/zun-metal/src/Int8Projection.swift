import Metal

/// Optional output rotation shares the command buffer with the input and GEMV passes.
struct Int8Projection {
    enum Failure: Error { case unsupported, invalidShape, allocation }
    let transform: MTLComputePipelineState
    let wide: MTLComputePipelineState
    let projection: MTLComputePipelineState
    let affine: MTLComputePipelineState
    let library: PipelineCache

    init(library: PipelineCache) throws {
        self.library = library
        affine = try library.pipeline("int4_gemv")
        transform = try library.pipeline("hadamard32")
        wide = try library.pipeline("hadamard128_input")
        projection = try library.pipeline("int8_gemv")
        guard wide.threadExecutionWidth == 32, transform.threadExecutionWidth == 32, projection.threadExecutionWidth == 32,
               affine.threadExecutionWidth == 32, affine.maxTotalThreadsPerThreadgroup >= 128,
               projection.maxTotalThreadsPerThreadgroup >= 128 else { throw Failure.unsupported }
    }

    struct Input {
        let row: MTLBuffer
        let kv: (MTLBuffer, MTLBuffer)?
    }

    func encode(command: MTLCommandBuffer, input: MTLBuffer, rows: Int,
                codes: MappedWeights.View, scales: MappedWeights.View,
                signs: MappedWeights.View, outputSigns: MappedWeights.View?,
                zeros: MappedWeights.View? = nil, inputOffset: Int = 0,
                destination: MTLBuffer? = nil, outputOffset: Int = 0,
                localKV: (MTLBuffer, MTLBuffer)? = nil, wideInput: Bool = false,
                 scaleStride: Int? = nil, scratch: VisitScratch? = nil) throws -> MTLBuffer {
        try encodeRows(command: command, inputs: [Input(row: input, kv: localKV)], rows: rows,
                       codes: codes, scales: scales, signs: signs, outputSigns: outputSigns,
                       zeros: zeros, inputOffset: inputOffset, destination: destination,
                       outputOffset: outputOffset, wideInput: wideInput, scaleStride: scaleStride, scratch: scratch)[0]
    }

    func encodeRows(command: MTLCommandBuffer, inputs: [Input], rows: Int,
                    codes: MappedWeights.View, scales: MappedWeights.View,
                    signs: MappedWeights.View, outputSigns: MappedWeights.View?,
                    zeros: MappedWeights.View? = nil, inputOffset: Int = 0,
                    destination: MTLBuffer? = nil, outputOffset: Int = 0,
                    wideInput: Bool = false, scaleStride: Int? = nil,
                    scratch: VisitScratch? = nil) throws -> [MTLBuffer] {
        guard let first = inputs.first, inputs.count <= 2 else { throw Failure.invalidShape }
        let input = first.row, localKV = first.kv
        let paired = inputs.count == 2
        if paired {
            guard zeros == nil, destination == nil, rows % 4 == 0, inputOffset == 0,
                  inputs[1].row.length == signs.count, (inputs[1].kv == nil) == (localKV == nil)
            else { throw Failure.invalidShape }
            if scratch?.pairedInt8 != true {
                return try inputs.map { source in
                    try encode(command: command, input: source.row, rows: rows, codes: codes,
                               scales: scales, signs: signs, outputSigns: outputSigns,
                               outputOffset: outputOffset, localKV: source.kv, wideInput: wideInput,
                               scaleStride: scaleStride, scratch: scratch)
                }
            }
        }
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
            guard let result = try (inverse ? destination : nil) ?? scratch?.take(polarity.count, privateStorage: !inverse)
                    ?? command.device.makeBuffer(length: polarity.count,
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
        let rotated = try inputs.map { source -> [MTLBuffer] in
            var parts = [try rotate(source.row, signs, inverse: false)]
            if let (k,v) = source.kv {
                guard rows == 8600, width == 2304, zeros == nil, outputSigns == nil,
                      inputOffset == 0, k.length == signs.count, v.length == signs.count
                else { throw Failure.invalidShape }
                parts.append(try rotate(k, signs, inverse: false))
                parts.append(try rotate(v, signs, inverse: false))
            }
            return parts
        }
        let outputs = try inputs.map { _ -> MTLBuffer in
            guard let output = try scratch?.take(rows * 4, privateStorage: outputSigns != nil)
                ?? command.device.makeBuffer(length: rows * 4,
                options: outputSigns == nil ? .storageModeShared : .storageModePrivate)
            else { throw Failure.allocation }
            return output
        }
        let pipeline = paired ? try library.pipeline("int8_gemv_pair") : (zeros == nil ? projection : affine)
        guard pipeline.threadExecutionWidth == 32, pipeline.maxTotalThreadsPerThreadgroup >= 128,
              let second = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        second.setComputePipelineState(pipeline)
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
        for (part, size) in sizes.enumerated() {
            second.setBuffer(codes.buffer, offset: codes.offset + start * Int(width), index: 0)
            second.setBuffer(rotated[0][part], offset: 0, index: 1)
            second.setBuffer(outputs[0], offset: start * 4, index: 2)
            if paired {
                second.setBuffer(rotated[1][part], offset: 0, index: 6)
                second.setBuffer(outputs[1], offset: start * 4, index: 7)
            }
            second.setBuffer(scales.buffer, offset: scales.offset + start * 2, index: 5)
            second.dispatchThreadgroups(MTLSize(width: (size + 3) / 4, height: 1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            start += size
        }
        second.endEncoding()
        if paired { scratch?.pairedDispatches += sizes.count }
        if let outputSigns { return try outputs.map { try rotate($0, outputSigns, inverse: true) } }
        return outputs
    }
}

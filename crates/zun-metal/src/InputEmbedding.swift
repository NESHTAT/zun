import Metal

struct InputEmbedding: Decodable {
    let token: Int
    let positions, signs: Int
    let codes8, scales8, codes4, scales4, zeros4: Int

    func encode(file: MappedWeights, pipeline: MTLComputePipelineState,
                command: MTLCommandBuffer) throws -> MTLBuffer {
        guard (0..<200058).contains(token), pipeline.threadExecutionWidth == 32
        else { throw MappedWeights.Failure.invalidRange }
        let map = try file.cachedView(start: positions, count: 200058 * 4)
        let position = Int(map.buffer.contents().load(fromByteOffset: map.offset + 4 * token, as: UInt32.self))
        guard position < 200058 else { throw MappedWeights.Failure.invalidRange }
        let affine = position >= 9984
        let row = affine ? position - 9984 : position
        func slice(_ base: Int, _ stride: Int) throws -> MappedWeights.View {
            guard base >= 0, base % 4 == 0, base <= Int.max - row * stride
            else { throw MappedWeights.Failure.invalidRange }
            let start = base + row * stride
            // Odd INT4 rows have 18-byte zero tables. Bind the aligned
            // address and let the kernel skip the two leading bytes.
            return try file.cachedView(start: start - start % 4, count: stride + start % 4)
        }
        let codes = try slice(affine ? codes4 : codes8, affine ? 1152 : 2304)
        let scales = try slice(affine ? scales4 : scales8, 72)
        let zeros = affine ? try slice(zeros4, 18) : codes
        let polarity = try file.cachedView(start: signs, count: 9216)
        guard let output = command.device.makeBuffer(length: 9216, options: .storageModeShared),
              let pass = command.makeComputeCommandEncoder() else { throw MappedWeights.Failure.buffer }
        pass.setComputePipelineState(pipeline)
        for (i, view) in [codes, scales, zeros, polarity].enumerated() {
            pass.setBuffer(view.buffer, offset: view.offset, index: i)
        }
        pass.setBuffer(output, offset: 0, index: 4)
        var mode: UInt32 = affine ? UInt32(1 + row * 18 % 4) : 0
        pass.setBytes(&mode, length: 4, index: 5)
        pass.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        pass.endEncoding()
        return output
    }
}

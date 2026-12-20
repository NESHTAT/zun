import Metal

/// One MLX affine matrix or one selected expert. No conversion to a dense matrix.
final class Qwen4Affine {
    enum Failure: Error { case shape, pipeline, allocation }
    let width, rows, bits: Int
    private let group: Int
    private let weights: [MTLBuffer]
    private let pipeline: MTLComputePipelineState

    init(library: PipelineCache, bits: Int, group: Int, width: Int, rows: Int,
         codes: MTLBuffer, scales: MTLBuffer, biases: MTLBuffer) throws {
        guard [4, 6, 8].contains(bits), group == 64 || (bits == 8 && group == 128),
              (1...8192).contains(width), width % group == 0, (1...248320).contains(rows),
              codes.length == width * rows * bits / 8,
              scales.length == width / group * rows * 2, biases.length == scales.length
        else { throw Failure.shape }
        let state = try library.pipeline("qwen4_affine\(bits)")
        guard state.threadExecutionWidth == 32, state.maxTotalThreadsPerThreadgroup >= 128,
              [codes, scales, biases].allSatisfy({ $0.device === state.device })
        else { throw Failure.pipeline }
        self.pipeline = state
        self.width = width
        self.bits = bits
        self.rows = rows
        self.group = group
        self.weights = [codes, scales, biases]
    }

    /// Contiguous token-major inputs/outputs. Offsets are measured in floats.
    func encode(input: MTLBuffer, output: MTLBuffer, positions: Int,
                outputOffset: Int = 0, command: MTLCommandBuffer) throws {
        guard (1...16).contains(positions), input.length == positions * width * 4,
              outputOffset >= 0, outputOffset <= output.length / 4 - positions * rows,
              input !== output, !weights.contains(where: { $0 === output }),
              input.device === pipeline.device, output.device === pipeline.device,
              command.device === pipeline.device else { throw Failure.shape }
        guard let encoder = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        encoder.setComputePipelineState(pipeline)
        for (slot, weight) in weights.enumerated() {
            encoder.setBuffer(weight, offset: 0, index: slot)
        }
        encoder.setBuffer(input, offset: 0, index: 3)
        encoder.setBuffer(output, offset: outputOffset * 4, index: 4)
        var shape = SIMD4<UInt32>(UInt32(width), UInt32(rows), UInt32(group), UInt32(positions))
        encoder.setBytes(&shape, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 5)
        encoder.dispatchThreadgroups(MTLSize(width: (rows + 3) / 4, height: (positions + 3) / 4, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        encoder.endEncoding()
    }
}

/// Wire the four input projections to the existing one-token recurrent kernel.
final class Qwen4DeltaProjection {
    private let projections: [Qwen4Affine]
    private let output: Qwen4Affine
    private let delta: Qwen4Delta
    private let projected, mixed: MTLBuffer

    init(device: MTLDevice, qkv: Qwen4Affine, z: Qwen4Affine, b: Qwen4Affine, a: Qwen4Affine,
         delta: Qwen4Delta, output: Qwen4Affine) throws {
        let inputs = [qkv, z, b, a]
        guard inputs.allSatisfy({ $0.width == 2048 && $0.bits == 8 }), inputs.map(\.rows) == [8192, 4096, 32, 32],
              output.width == 4096, output.rows == 2048, output.bits == 8, delta.state.device === device
        else { throw Qwen4Affine.Failure.shape }
        guard let projected = device.makeBuffer(length: 12352 * 4, options: .storageModePrivate),
              let mixed = device.makeBuffer(length: 4096 * 4, options: .storageModePrivate)
        else { throw Qwen4Affine.Failure.allocation }
        self.projections = inputs
        self.delta = delta
        self.output = output
        self.projected = projected
        self.mixed = mixed
    }

    /// The caller must discard the uncommitted command buffer on any encoding error.
    func encode(input: MTLBuffer, result: MTLBuffer, command: MTLCommandBuffer) throws {
        guard result.length == 2048 * 4 else { throw Qwen4Affine.Failure.shape }
        var offset = 0
        for projection in projections {
            try projection.encode(input: input, output: projected, positions: 1,
                                  outputOffset: offset, command: command)
            offset += projection.rows
        }
        try delta.encode(input: projected, output: mixed, command: command)
        try output.encode(input: mixed, output: result, positions: 1, command: command)
    }
}

import Metal

/// One contiguous GGUF type-12 matrix. Offsets into the output are in floats.
final class Q4K {
    enum Failure: Error { case shape, pipeline, allocation }
    private let weights: MTLBuffer
    private let pipeline: MTLComputePipelineState
    private let width, rows: Int

    init(library: PipelineCache, weights: MTLBuffer, width: Int, rows: Int) throws {
        guard (256...65536).contains(width), width % 256 == 0,
              (1...262144).contains(rows), weights.length == rows * (width / 256) * 144
        else { throw Failure.shape }
        let state = try library.pipeline("zun_q4k")
        guard state.device === weights.device, state.threadExecutionWidth == 32,
              state.maxTotalThreadsPerThreadgroup >= 128 else { throw Failure.pipeline }
        self.pipeline = state
        self.weights = weights
        self.width = width
        self.rows = rows
    }

    func encode(input: MTLBuffer, output: MTLBuffer, positions: Int,
                outputOffset: Int = 0, command: MTLCommandBuffer) throws {
        guard (1...16).contains(positions), input.length == positions * width * 4,
              outputOffset >= 0, outputOffset <= output.length / 4 - positions * rows,
              input !== output, weights !== output, weights !== input,
              input.device === pipeline.device, output.device === pipeline.device,
              command.device === pipeline.device else { throw Failure.shape }
        guard let encoder = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(weights, offset: 0, index: 0)
        encoder.setBuffer(input, offset: 0, index: 1)
        encoder.setBuffer(output, offset: outputOffset * 4, index: 2)
        var shape = SIMD4<UInt32>(UInt32(width / 256), UInt32(rows), UInt32(positions), 0)
        encoder.setBytes(&shape, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 3)
        encoder.dispatchThreadgroups(MTLSize(width: (rows + 3) / 4, height: (positions + 3) / 4, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        encoder.endEncoding()
    }
}

import Metal

/// One token on a serial queue. Only the eight selected banks and the
/// separately quantized shared expert are visible to the kernels.
final class Qwen4Experts {
    enum Failure: Error { case shape, pipeline, allocation }
    static let routedBytes = 8 * 3 * 589824
    static let sharedBytes = 3 * 1081344
    private let activate, down, mix: MTLComputePipelineState
    private let hidden, rows: MTLBuffer

    init(library: PipelineCache) throws {
        let a = try library.pipeline("qwen4_moe_activate")
        let d = try library.pipeline("qwen4_moe_down")
        let m = try library.pipeline("qwen4_moe_mix")
        guard [a, d, m].allSatisfy({ $0.threadExecutionWidth == 32 && $0.maxTotalThreadsPerThreadgroup >= 128 })
        else { throw Failure.pipeline }
        guard let h = a.device.makeBuffer(length: 9 * 512 * 4, options: .storageModePrivate),
              let r = a.device.makeBuffer(length: 9 * 2048 * 4, options: .storageModePrivate)
        else { throw Failure.allocation }
        activate = a
        down = d
        mix = m
        hidden = h
        rows = r
    }

    /// Gains are eight normalized router probabilities followed by the shared sigmoid.
    func encode(input: MTLBuffer, routed: MTLBuffer, shared: MTLBuffer, gains: [Float],
                output: MTLBuffer, command: MTLCommandBuffer) throws {
        guard gains.count == 9, gains.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              abs(gains.prefix(8).reduce(0, +) - 1) < 1e-5,
              input.length == 8192, output.length == 8192, input !== output,
              routed.length == Self.routedBytes, shared.length == Self.sharedBytes,
              command.device === activate.device,
              [input, routed, shared, output].allSatisfy({ $0.device === command.device })
        else { throw Failure.shape }
        func project(_ pipeline: MTLComputePipelineState, _ x: MTLBuffer, _ y: MTLBuffer,
                     count: Int) throws {
            guard let encoder = command.makeComputeCommandEncoder() else { throw Failure.allocation }
            encoder.setComputePipelineState(pipeline)
            for (slot, buffer) in [routed, shared, x, y].enumerated() {
                encoder.setBuffer(buffer, offset: 0, index: slot)
            }
            encoder.dispatchThreadgroups(MTLSize(width: count / 4, height: 9, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            encoder.endEncoding()
        }
        try project(activate, input, hidden, count: 512)
        try project(down, hidden, rows, count: 2048)
        guard let encoder = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        encoder.setComputePipelineState(mix)
        encoder.setBuffer(rows, offset: 0, index: 0)
        gains.withUnsafeBytes { bytes in
            encoder.setBytes(bytes.baseAddress!, length: bytes.count, index: 1)
        }
        encoder.setBuffer(output, offset: 0, index: 2)
        encoder.dispatchThreadgroups(MTLSize(width: 16, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        encoder.endEncoding()
    }
}

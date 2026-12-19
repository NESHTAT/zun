import Metal

// One layer of one sequence. The caller owns projections and queue order.
final class Qwen4Delta {
    enum Failure: Error { case shape, allocation, pipeline }
    let history, state: MTLBuffer
    private let features, readout: MTLBuffer
    private let conv, update, gate: MTLComputePipelineState
    private let filter, rates, bias, scale: MTLBuffer

    init(library: PipelineCache, filter: MTLBuffer, rates: MTLBuffer,
         bias: MTLBuffer, scale: MTLBuffer) throws {
        guard filter.length == 8192 * 4 * 4, rates.length == 32 * 4,
              bias.length == 32 * 4, scale.length == 128 * 4 else { throw Failure.shape }
        self.filter = filter
        self.rates = rates
        self.bias = bias
        self.scale = scale
        conv = try library.pipeline("qwen4_delta_conv")
        update = try library.pipeline("qwen4_delta_update")
        gate = try library.pipeline("qwen4_delta_gate")
        guard [conv, update, gate].allSatisfy({ $0.threadExecutionWidth == 32 && $0.maxTotalThreadsPerThreadgroup >= 128 })
        else { throw Failure.pipeline }
        let device = conv.device
        func allocate(_ count: Int, persistent: Bool = false) throws -> MTLBuffer {
            guard let b = device.makeBuffer(length: count * 4,
                options: persistent ? .storageModeShared : .storageModePrivate) else { throw Failure.allocation }
            if persistent { memset(b.contents(), 0, b.length) }
            return b
        }
        history = try allocate(3 * 8192, persistent: true)
        state = try allocate(32 * 128 * 128, persistent: true)
        features = try allocate(8192)
        readout = try allocate(4096)
    }

    func encode(input: MTLBuffer, output: MTLBuffer, command: MTLCommandBuffer) throws {
        guard input.length == 12352 * 4, output.length == 4096 * 4 else { throw Failure.shape }
        func run(_ kernel: MTLComputePipelineState, _ buffers: [MTLBuffer], threads: Int) throws {
            guard let encoder = command.makeComputeCommandEncoder() else { throw Failure.allocation }
            encoder.setComputePipelineState(kernel)
            for (slot, buffer) in buffers.enumerated() { encoder.setBuffer(buffer, offset: 0, index: slot) }
            encoder.dispatchThreadgroups(MTLSize(width: threads / 128, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            encoder.endEncoding()
        }
        try run(conv, [input, filter, history, features], threads: 8192)
        try run(update, [features, input, rates, bias, state, readout], threads: 4096 * 32)
        try run(gate, [readout, input, scale, output], threads: 32 * 32)
    }
}

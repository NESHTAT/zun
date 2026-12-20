import Foundation

func checkQwen4Experts() throws {
    let monitor = try InferenceGuard(memory: InferenceGuard.MemoryGate())
    try monitor.start()
    guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
          let queue = device.makeCommandQueue() else { throw Qwen4Experts.Failure.allocation }
    let source = try ["qwen4_affine", "qwen4_moe"].map {
        try String(contentsOfFile: "kernels/\($0).metal", encoding: .utf8)
    }.joined(separator: "\n")
    let options = MTLCompileOptions()
    options.fastMathEnabled = false
    let experts = try Qwen4Experts(library: PipelineCache(device.makeLibrary(source: source, options: options)))
    func allocate(_ count: Int) throws -> MTLBuffer {
        guard let buffer = device.makeBuffer(length: count, options: .storageModeShared)
        else { throw Qwen4Experts.Failure.allocation }
        return buffer
    }
    let routed = try allocate(Qwen4Experts.routedBytes)
    let shared = try allocate(Qwen4Experts.sharedBytes)
    for rank in 0...8 {
        let size = rank == 8 ? 1048576 : 524288
        let groups = rank == 8 ? 8192 : 16384
        let stride = size + groups * 4
        let bank = rank == 8 ? shared.contents() : routed.contents() + rank * 3 * stride
        for p in 0..<3 {
            try monitor.step()
            let codes = (bank + p * stride).assumingMemoryBound(to: UInt8.self)
            // The byte pattern repeats every 13 * 256 bytes.
            let period = 13 * 256
            for i in 0..<period {
                let offset = p * stride + i
                codes[i] = UInt8(truncatingIfNeeded: offset * 17 + rank * 73 + offset / 13)
            }
            for i in Swift.stride(from: period, to: size, by: period) {
                (codes + i).update(from: codes, count: min(period, size - i))
            }
            let scales = (bank + p * stride + size).assumingMemoryBound(to: UInt16.self)
            for i in 0..<groups {
                scales[i] = 0x3c00
                let offset = (p * stride + size) / 2 + i
                scales[groups + i] = UInt16((-Float(offset % 7) / 16).bitPattern >> 16)
            }
        }
    }
    let input = try allocate(8192)
    let output = try allocate(8192)
    let x = input.contents().assumingMemoryBound(to: Float.self)
    x.initialize(repeating: 0, count: 2048)
    x[64] = -0.25
    x[2047] = 1
    guard let command = queue.makeCommandBuffer() else { throw Qwen4Experts.Failure.allocation }
    let gains = (1...8).map { Float($0) / 36 } + [0.375]
    try experts.encode(input: input, routed: routed, shared: shared, gains: gains, output: output, command: command)
    try monitor.step()
    command.commit()
    command.waitUntilCompleted()
    try monitor.step()
    guard command.status == .completed else { throw Qwen4Experts.Failure.pipeline }
    FileHandle.standardOutput.write(Data(bytes: output.contents(), count: output.length))
}

try checkQwen4Experts()

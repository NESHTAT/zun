import Foundation

func checkDelta() throws {
    let stable = ProcessInfo.processInfo.environment["ZUN_TEST_STABLE_SWAP"] == "1"
    let memory = InferenceGuard.MemoryGate(stableSwap: stable)
    let monitor = try InferenceGuard(memory: memory)
    try monitor.start()
    guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
          let queue = device.makeCommandQueue() else { throw Qwen4Delta.Failure.allocation }
    let source = try String(contentsOfFile: "kernels/qwen4_delta.metal", encoding: .utf8)
    let options = MTLCompileOptions()
    options.fastMathEnabled = false
    let library = PipelineCache(try device.makeLibrary(source: source, options: options))
    func upload(_ count: Int, _ seed: Int) throws -> MTLBuffer {
        var values = [Float]()
        for i in 0..<count {
            let n = (i * 13 + (i / 11) * 7 + seed * 31) % 127
            values.append(Float(n - 63) / 64)
        }
        guard let b = device.makeBuffer(bytes: values, length: count * 4, options: .storageModeShared)
        else { throw Qwen4Delta.Failure.allocation }
        return b
    }
    let block = try Qwen4Delta(library: library, filter: upload(32768, 1), rates: upload(32, 2),
                               bias: upload(32, 3), scale: upload(128, 4))
    var results = Data()
    for seed in 5...9 {
        guard let cmd = queue.makeCommandBuffer(),
              let output = device.makeBuffer(length: 4096 * 4, options: .storageModeShared)
        else { throw Qwen4Delta.Failure.allocation }
        try block.encode(input: upload(12352, seed), output: output, command: cmd)
        try monitor.step()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw Qwen4Delta.Failure.pipeline }
        try monitor.step()
        results.append(Data(bytes: output.contents(), count: output.length))
    }
    for b in [block.state, block.history] { results.append(Data(bytes: b.contents(), count: b.length)) }
    try memory.check()
    FileHandle.standardOutput.write(results)
}

try checkDelta()

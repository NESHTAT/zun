import Foundation

func checkQwen4Affine() throws {
    let memory = InferenceGuard.MemoryGate()
    let monitor = try InferenceGuard(memory: memory)
    try monitor.start()
    guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
          let queue = device.makeCommandQueue() else { throw Qwen4Affine.Failure.allocation }
    let source = try String(contentsOfFile: "kernels/qwen4_affine.metal", encoding: .utf8)
    let options = MTLCompileOptions()
    options.fastMathEnabled = false
    let library = PipelineCache(try device.makeLibrary(source: source, options: options))
    func upload<T>(_ values: [T]) throws -> MTLBuffer {
        try values.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress,
                  let buffer = device.makeBuffer(bytes: start, length: bytes.count, options: .storageModeShared)
            else { throw Qwen4Affine.Failure.allocation }
            return buffer
        }
    }
    var data = Data()
    for (bits, group, width, positions) in [(4,64,512,16), (6,64,2048,5), (8,64,192,1), (8,128,512,3)] {
        let rows = 7
        let count = width * rows / group
        let codes = (0..<(width * rows * bits / 8)).map { UInt8(truncatingIfNeeded: $0 * 37 + $0 / 11 + 13) }
        let scales: [UInt16] = (0..<count).map { $0 % 3 == 0 ? 0xbc00 : 0x3c80 }
        let biases: [UInt16] = (0..<count).map { $0 % 2 == 0 ? 0xbf00 : 0x3e80 }
        let values = (0..<(width * positions)).map { Float(($0 * 7 + $0 / 13) % 31 - 15) / 32 }
        let projection = try Qwen4Affine(library: library, bits: bits, group: group, width: width,
                                          rows: rows, codes: upload(codes), scales: upload(scales),
                                          biases: upload(biases))
        let input = try upload(values)
        let output = try upload([Float](repeating: -123, count: positions * rows + 8))
        guard let command = queue.makeCommandBuffer() else { throw Qwen4Affine.Failure.allocation }
        try projection.encode(input: input, output: output, positions: positions, outputOffset: 4, command: command)
        try monitor.step()
        command.commit()
        command.waitUntilCompleted()
        try monitor.step()
        guard command.status == .completed else { throw Qwen4Affine.Failure.pipeline }
        data.append(Data(bytes: output.contents(), count: output.length))
    }
    try memory.check()
    FileHandle.standardOutput.write(data)
}

try checkQwen4Affine()

import Foundation
import Metal

func checkQ4K() throws {
    let memory = InferenceGuard.MemoryGate()
    let monitor = try InferenceGuard(memory: memory)
    try monitor.start()
    guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
          let queue = device.makeCommandQueue() else { throw Q4K.Failure.allocation }
    let source = try String(contentsOfFile: "kernels/q4k.metal", encoding: .utf8)
    let options = MTLCompileOptions()
    options.fastMathEnabled = false
    let library = PipelineCache(try device.makeLibrary(source: source, options: options))
    func upload<T>(_ values: [T]) throws -> MTLBuffer {
        try values.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress,
                  let buffer = device.makeBuffer(bytes: start, length: bytes.count, options: .storageModeShared)
            else { throw Q4K.Failure.allocation }
            return buffer
        }
    }
    var data = Data()
    for (width, positions) in [(256,16), (4096,3), (6656,5), (19968,1)] {
        let rows = 7
        let size = rows * (width / 256) * 144
        var packed = (0..<size).map { UInt8(truncatingIfNeeded: $0 * 37 + $0 / 11 + 13) }
        for i in stride(from: 0, to: size, by: 144) {
            packed[i..<(i+4)] = [0, 0x20, 0, 0x24]
        }
        let projection = try Q4K(library: library, weights: upload(packed), width: width, rows: rows)
        var values = [Float](repeating: 0, count: positions * width)
        for t in 0..<positions {
            for i in 0..<width {
                let code = (i * 7 + i / 13 + t) % 5
                values[t * width + i] = code == 0 ? 1 : (code == 1 ? -1 : 0)
            }
        }
        let output = try upload([Float](repeating: -123, count: positions * rows + 8))
        guard let command = queue.makeCommandBuffer() else { throw Q4K.Failure.allocation }
        try projection.encode(input: upload(values), output: output, positions: positions,
                              outputOffset: 4, command: command)
        try monitor.step()
        command.commit()
        command.waitUntilCompleted()
        try monitor.step()
        guard command.status == .completed else { throw Q4K.Failure.pipeline }
        data.append(Data(bytes: output.contents(), count: output.length))
    }
    try memory.check()
    FileHandle.standardOutput.write(data)
}

try checkQ4K()

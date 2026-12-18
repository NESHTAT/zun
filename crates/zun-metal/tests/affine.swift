import Foundation
import Metal

// Compare the grouped sliced path with eight independent projections.
// Nonconsecutive physical IDs and a shuffled order exercise both strides.
func compareAffine() throws {
    let memory = InferenceGuard.MemoryGate()
    let guardrail = try InferenceGuard(memory: memory)
    try guardrail.start()
    let ids: [UInt32] = [9, 3, 5, 0, 7, 1, 8, 2]
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    guard FileManager.default.createFile(atPath: url.path, contents: nil)
    else { throw CocoaError(.fileWriteUnknown) }
    defer { try? FileManager.default.removeItem(at: url) }
    let handle = try FileHandle(forWritingTo: url)
    var cursor = 0
    func bank(_ bytes: Int, count: Int = 10, pattern: (Int, Int) -> UInt8) throws -> Int {
        let start = cursor
        for id in 0..<count {
            let size = min(bytes, 4096)
            let block = Data((0..<size).map { pattern(id, $0) })
            var data = Data(capacity: bytes)
            while data.count < bytes { data.append(block.prefix(min(size, bytes - data.count))) }
            try handle.write(contentsOf: data)
            cursor += bytes
        }
        return start
    }
    func projection(_ width: Int) throws -> SelectedExperts.Projection {
        let n = 2304 * width
        func sign(_ id: Int, _ i: Int) -> UInt8 {
            (i / 4 + id * 3) % 7 < 3 ? 255 : (i % 4 == 0 ? 1 : 0)
        }
        return try SelectedExperts.Projection(
            packed: bank(n / 2) { UInt8(truncatingIfNeeded: $0 * 37 + $1 * 13 + $1 / 19) },
            scales: bank(n / 32) { $1 % 2 == 0 ? UInt8(($0 + $1) % 128) : 0x3c },
            global: nil, zeros: bank(n / 128) { UInt8(truncatingIfNeeded: $0 * 17 + $1 * 7) },
            inputSigns: bank(width * 4, count: 1, pattern: sign),
            outputSigns: bank(2304 * 4, pattern: sign))
    }
    let layer = try SelectedExperts.Layer(up: projection(2304), down: projection(1152))
    try handle.close()
    var info = stat()
    guard stat(url.path, &info) == 0, let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue() else { throw SelectedExperts.Failure.allocation }
    let file = try MappedWeights(path: url.path,
        expected: .init(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino, length: cursor),
        device: device, sessionMapping: true)
    let source = try ["int8", "nvfp4_gemv", "experts"].map {
        try String(contentsOfFile: "kernels/\($0).metal", encoding: .utf8)
    }.joined(separator: "\n")
    let experts = try SelectedExperts(library: PipelineCache(device.makeLibrary(source: source, options: nil)))
    let input = device.makeBuffer(bytes: (0..<2304).map { Float($0 % 53 - 26) / 31 },
                                  length: 9216, options: .storageModeShared)!
    let weights = device.makeBuffer(bytes: (1...8).map { Float($0) / 5 }, length: 32, options: .storageModeShared)!
    let reference = queue.makeCommandBuffer()!, grouped = queue.makeCommandBuffer()!
    let expected = try experts.evaluate(layer, input, weights, reference) { p, src, dst, width in
        let n = width * 2304
        let signs = try file.cachedView(start: p.inputSigns!, count: width * 4)
        for (rank, id) in ids.enumerated() {
            func slice(_ base: Int, _ size: Int) throws -> MappedWeights.View {
                try file.cachedView(start: base + Int(id) * size, count: size)
            }
            _ = try experts.integer.encode(command: reference, input: src, rows: 2304,
                codes: slice(p.packed, n / 2), scales: slice(p.scales, n / 32),
                signs: signs, outputSigns: slice(p.outputSigns!, 9216), zeros: slice(p.zeros!, n / 128),
                inputOffset: width == 2304 ? 0 : rank * width * 4,
                destination: dst, outputOffset: rank * 9216)
        }
    }
    let scratch = try SelectedExperts.Scratch(device, affine: true)
    let actual = try experts.encode(layer, file: file, ids: ids, input: input,
                                    weights: weights, command: grouped, scratch: scratch)
    try guardrail.start()
    for command in [reference, grouped] {
        try guardrail.step()
        try memory.check()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw SelectedExperts.Failure.unsupported }
        print("GPU ms:", (command.gpuEndTime - command.gpuStartTime) * 1000)
    }
    try memory.check()
    for (a, b) in [(expected.0, actual.0), (expected.1, actual.1)] {
        let values = UnsafeBufferPointer(start: a.contents().assumingMemoryBound(to: Float.self), count: a.length / 4)
        precondition(values.allSatisfy(\.isFinite) && values.contains { abs($0) > 0.001 })
        precondition(a.length == b.length && memcmp(a.contents(), b.contents(), a.length) == 0)
        print("bitwise identical floats:", values.count)
    }
}

try compareAffine()

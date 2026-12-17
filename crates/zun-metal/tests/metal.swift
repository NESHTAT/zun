import Foundation
import Metal

// Test-only adapter for Rust-generated fixtures. No persistent shader cache or model I/O.
struct Request: Decodable {
    struct Sample: Decodable {
        let width: UInt32
        let epsilon: Float?
        let vector: [Float]?
        let input: [Float]?
        let packed: [UInt8]?
        let scales: [UInt8]?
        let global: Float?
        let scale: [Float]?
    }
    let kernel: String
    let source: String
    let cases: [Sample]
}

enum CheckError: Error { case noDevice, allocation, invalidDispatch, execution }

func run(_ request: Request) throws -> [[Float]] {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue(),
          let command = queue.makeCommandBuffer() else { throw CheckError.noDevice }
    let library = try device.makeLibrary(source: request.source, options: nil)
    guard let kernel = library.makeFunction(name: request.kernel),
          let encoder = command.makeComputeCommandEncoder() else { throw CheckError.invalidDispatch }
    let pipeline = try device.makeComputePipelineState(function: kernel)
    let lanes = pipeline.threadExecutionWidth
    let groups = 4
    let threads = groups * lanes
    guard lanes >= 4, threads <= pipeline.maxTotalThreadsPerThreadgroup else { throw CheckError.invalidDispatch }
    encoder.setComputePipelineState(pipeline)
    var results: [(MTLBuffer, Int)] = []
    for sample in request.cases {
        var width = sample.width
        let x: MTLBuffer
        let count: Int
        if request.kernel == "nvfp4_gemv" {
            guard width > 0, width % 16 == 0, let packed = sample.packed, !packed.isEmpty,
                  let scales = sample.scales, scales.count * 8 == packed.count,
                  scales.allSatisfy({ $0 < 127 }), var global = sample.global, global.isFinite, global > 0
            else { throw CheckError.invalidDispatch }
            guard let bytes = device.makeBuffer(bytes: packed, length: packed.count, options: .storageModeShared),
                  let factors = device.makeBuffer(bytes: scales, length: scales.count, options: .storageModeShared)
            else { throw CheckError.allocation }
            encoder.setBuffer(factors, offset: 0, index: 5)
            encoder.setBytes(&global, length: MemoryLayout<Float>.size, index: 6)
            x = bytes
            count = packed.count * 2
        } else {
            guard let input = sample.input, !input.isEmpty else { throw CheckError.invalidDispatch }
            count = input.count
            guard let bytes = device.makeBuffer(bytes: input, length: count * MemoryLayout<Float>.stride,
                                                options: .storageModeShared) else { throw CheckError.allocation }
            x = bytes
        }
        guard width > 0, count > 0, count % Int(width) == 0 else { throw CheckError.invalidDispatch }
        let rows = count / Int(width)
        let operand: [Float]
        let outputs: Int
        let blocks: Int
        switch request.kernel {
        case "gemv", "nvfp4_gemv":
            guard let vector = sample.vector, vector.count == Int(width),
                  var rowCount = UInt32(exactly: rows) else { throw CheckError.invalidDispatch }
            encoder.setBytes(&rowCount, length: MemoryLayout<UInt32>.size, index: 4)
            operand = vector
            blocks = (rows + groups - 1) / groups
            outputs = rows
        case "rms_norm":
            guard var epsilon = sample.epsilon, epsilon > 0,
                  sample.scale == nil || sample.scale?.count == Int(width) else { throw CheckError.invalidDispatch }
            var scaled: UInt32 = sample.scale == nil ? 0 : 1
            encoder.setBytes(&epsilon, length: MemoryLayout<Float>.size, index: 4)
            encoder.setBytes(&scaled, length: MemoryLayout<UInt32>.size, index: 5)
            operand = sample.scale ?? [1]
            blocks = rows
            outputs = count
        default: throw CheckError.invalidDispatch
        }
        guard let w = device.makeBuffer(bytes: operand, length: operand.count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let y = device.makeBuffer(length: outputs * MemoryLayout<Float>.stride, options: .storageModeShared) else { throw CheckError.allocation }
        encoder.setBuffer(x, offset: 0, index: 0)
        encoder.setBuffer(w, offset: 0, index: 1)
        encoder.setBuffer(y, offset: 0, index: 2)
        encoder.setBytes(&width, length: MemoryLayout<UInt32>.size, index: 3)
        encoder.dispatchThreadgroups(MTLSize(width: blocks, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        results.append((y, outputs))
    }
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    if let error = command.error { throw error }
    guard command.status == .completed else { throw CheckError.execution }
    return results.map { buffer, count in
        Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: Float.self), count: count))
    }
}

do {
    let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
    FileHandle.standardOutput.write(try JSONEncoder().encode(run(request)))
} catch {
    FileHandle.standardError.write(Data("Metal test failed: \(error)\n".utf8))
    exit(1)
}

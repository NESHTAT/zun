import Foundation
import Metal

// Test-only adapter for Rust-generated fixtures. No persistent shader cache or model I/O.
struct Request: Decodable {
    struct Sample: Decodable {
        let width: UInt32
        let epsilon: Float
        let input: [Float]
        let scale: [Float]?
    }
    let source: String
    let cases: [Sample]
}

enum CheckError: Error { case noDevice, allocation, invalidDispatch, execution }

func run(_ request: Request) throws -> [[Float]] {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue(),
          let command = queue.makeCommandBuffer() else { throw CheckError.noDevice }
    let library = try device.makeLibrary(source: request.source, options: nil)
    guard let kernel = library.makeFunction(name: "rms_norm"),
          let encoder = command.makeComputeCommandEncoder() else { throw CheckError.invalidDispatch }
    let pipeline = try device.makeComputePipelineState(function: kernel)
    let lanes = pipeline.threadExecutionWidth
    let threads = 4 * lanes
    guard lanes >= 4, threads <= pipeline.maxTotalThreadsPerThreadgroup else { throw CheckError.invalidDispatch }
    encoder.setComputePipelineState(pipeline)
    var results: [(MTLBuffer, Int)] = []
    for sample in request.cases {
        var width = sample.width
        var epsilon = sample.epsilon
        var scaled: UInt32 = sample.scale == nil ? 0 : 1
        let count = sample.input.count
        guard width > 0, count > 0, count % Int(width) == 0,
              sample.scale == nil || sample.scale?.count == Int(width) else { throw CheckError.invalidDispatch }
        let bytes = count * MemoryLayout<Float>.stride
        let scale = sample.scale ?? [1]
        guard let x = device.makeBuffer(bytes: sample.input, length: bytes, options: .storageModeShared),
              let w = device.makeBuffer(bytes: scale, length: scale.count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let y = device.makeBuffer(length: bytes, options: .storageModeShared) else { throw CheckError.allocation }
        encoder.setBuffer(x, offset: 0, index: 0)
        encoder.setBuffer(w, offset: 0, index: 1)
        encoder.setBuffer(y, offset: 0, index: 2)
        encoder.setBytes(&width, length: MemoryLayout<UInt32>.size, index: 3)
        encoder.setBytes(&epsilon, length: MemoryLayout<Float>.size, index: 4)
        encoder.setBytes(&scaled, length: MemoryLayout<UInt32>.size, index: 5)
        encoder.dispatchThreadgroups(MTLSize(width: count / Int(width), height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        results.append((y, count))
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

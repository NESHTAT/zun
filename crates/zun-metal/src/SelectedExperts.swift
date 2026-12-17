import Metal

/// Bind only the eight experts selected by a completed router dispatch.
struct SelectedExperts {
    enum Failure: Error { case invalidLayout, allocation, unsupported }
    struct Projection: Decodable {
        let packed: Int
        let scales: Int
        let global: Int
    }
    struct Layer: Decodable {
        let up: Projection
        let down: Projection
    }
    let gemv: MTLComputePipelineState
    let activate: MTLComputePipelineState
    let mix: MTLComputePipelineState

    init(library: MTLLibrary) throws {
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else { throw Failure.unsupported }
            let p = try library.device.makeComputePipelineState(function: fn)
            guard p.threadExecutionWidth == 32, p.maxTotalThreadsPerThreadgroup >= 128
            else { throw Failure.unsupported }
            return p
        }
        gemv = try pipeline("nvfp4_gemv")
        activate = try pipeline("inkling_activate")
        mix = try pipeline("inkling_mix")
    }

    func encode(_ layer: Layer, file: MappedWeights, ids: [UInt32], input: MTLBuffer,
                weights: MTLBuffer, command: MTLCommandBuffer) throws -> (MTLBuffer, MTLBuffer, Int) {
        guard ids.count == 8, Set(ids).count == 8, ids.allSatisfy({ $0 < 128 }),
              input.length == 2304 * 4, weights.length == 8 * 4 else { throw Failure.invalidLayout }
        let device = command.device
        guard let projected = device.makeBuffer(length: 8 * 2304 * 4, options: .storageModePrivate),
              let hidden = device.makeBuffer(length: 8 * 1152 * 4, options: .storageModePrivate),
              let rows = device.makeBuffer(length: 8 * 2304 * 4, options: .storageModeShared),
              let output = device.makeBuffer(length: 2304 * 4, options: .storageModeShared)
        else { throw Failure.allocation }
        let threads = MTLSize(width: 128, height: 1, depth: 1)
        var mapped = 0
        func project(_ projection: Projection, _ src: MTLBuffer, _ dst: MTLBuffer, width: Int) throws {
            var columns = UInt32(width)
            var count: UInt32 = 2304
            func view(_ start: Int, _ index: Int, _ bytes: Int) throws -> MappedWeights.View {
                guard start >= 0, start <= Int.max - index * bytes else { throw Failure.invalidLayout }
                let v = try file.view(start: start + index * bytes, count: bytes)
                mapped += v.buffer.length
                return v
            }
            let globals = try view(projection.global, 0, 128 * 4)
            guard let e = command.makeComputeCommandEncoder() else { throw Failure.allocation }
            defer { e.endEncoding() }
            e.setComputePipelineState(gemv)
            e.setBytes(&columns, length: 4, index: 3)
            e.setBytes(&count, length: 4, index: 4)
            for (rank, id) in ids.enumerated() {
                let expert = Int(id)
                let codes = try view(projection.packed, expert, 2304 * width / 2)
                let scales = try view(projection.scales, expert, 2304 * width / 16)
                e.setBuffer(codes.buffer, offset: codes.offset, index: 0)
                e.setBuffer(src, offset: width == 2304 ? 0 : rank * width * 4, index: 1)
                e.setBuffer(dst, offset: rank * 2304 * 4, index: 2)
                e.setBuffer(scales.buffer, offset: scales.offset, index: 5)
                e.setBuffer(globals.buffer, offset: globals.offset + expert * 4, index: 6)
                e.dispatchThreadgroups(MTLSize(width: 576, height: 1, depth: 1), threadsPerThreadgroup: threads)
            }
        }
        try project(layer.up, input, projected, width: 2304)
        guard let a = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        a.setComputePipelineState(activate)
        a.setBuffer(projected, offset: 0, index: 0)
        a.setBuffer(hidden, offset: 0, index: 1)
        a.dispatchThreadgroups(MTLSize(width: 72, height: 1, depth: 1), threadsPerThreadgroup: threads)
        a.endEncoding()
        try project(layer.down, hidden, rows, width: 1152)
        guard let m = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        m.setComputePipelineState(mix)
        m.setBuffer(rows, offset: 0, index: 0)
        m.setBuffer(weights, offset: 0, index: 1)
        m.setBuffer(output, offset: 0, index: 2)
        m.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1), threadsPerThreadgroup: threads)
        m.endEncoding()
        return (rows, output, mapped)
    }
}

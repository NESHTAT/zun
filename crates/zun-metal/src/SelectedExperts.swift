import Metal

/// The sliced reference path and GPU-indexed path share activation and mixing.
struct SelectedExperts {
    // One scratch set for a serial prefix session. The mixture is consumed
    // by OutputConv before the next router wait. Standalone callers retain
    // independent result buffers by default.
    struct Scratch {
        let projected, hidden, rows, output: MTLBuffer
        let rotations: Rotations?

        init(_ device: MTLDevice, affine: Bool = false) throws {
            guard let projected = device.makeBuffer(length: 8 * 2304 * 4, options: .storageModePrivate),
                  let hidden = device.makeBuffer(length: 8 * 1152 * 4, options: .storageModePrivate),
                  let rows = device.makeBuffer(length: 8 * 2304 * 4, options: .storageModeShared),
                  let output = device.makeBuffer(length: 2304 * 4, options: .storageModeShared)
            else { throw Failure.allocation }
            self.projected = projected
            self.hidden = hidden
            self.rows = rows
            self.output = output
            rotations = try affine ? Rotations(device) : nil
        }
    }
    struct Rotations {
        let input, result: MTLBuffer

        init(_ device: MTLDevice) throws {
            guard let input = device.makeBuffer(length: 8 * 1152 * 4, options: .storageModePrivate),
                  let result = device.makeBuffer(length: 8 * 2304 * 4, options: .storageModePrivate)
            else { throw Failure.allocation }
            self.input = input
            self.result = result
        }
    }
    enum Failure: Error { case invalidLayout, allocation, unsupported }
    struct Projection: Decodable {
        let packed: Int
        let scales: Int
        let global: Int?
        let zeros, inputSigns, outputSigns: Int?
    }
    struct Layer: Decodable {
        let up: Projection
        let down: Projection
    }
    let gemv: MTLComputePipelineState
    let integer: Int8Projection
    let activate: MTLComputePipelineState
    let mix: MTLComputePipelineState

    init(library: PipelineCache) throws {
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            let p = try library.pipeline(name)
            guard p.threadExecutionWidth == 32, p.maxTotalThreadsPerThreadgroup >= 128
            else { throw Failure.unsupported }
            return p
        }
        gemv = try pipeline("nvfp4_gemv")
        integer = try Int8Projection(library: library)
        activate = try pipeline("inkling_activate")
        mix = try pipeline("inkling_mix")
    }

    // Keep eight disjoint slices rather than binding a bank of 128 experts.
    // Up has one shared input. Down has one activation per router rank.
    private func affine(_ p: Projection, file: MappedWeights, ids: [UInt32],
                        source: MTLBuffer, destination: MTLBuffer, width: Int,
                        buffers: Rotations, command: MTLCommandBuffer) throws {
        guard let zeros = p.zeros, let ins = p.inputSigns, let outs = p.outputSigns,
              width == 2304 || width == 1152,
              source.length == (width == 2304 ? 1 : 8) * width * 4,
              destination.length == 8 * 2304 * 4 else { throw Failure.invalidLayout }
        func slice(_ base: Int, _ expert: Int, _ bytes: Int) throws -> MappedWeights.View {
            guard base >= 0, base <= Int.max - expert * bytes else { throw Failure.invalidLayout }
            return try file.expertView(start: base + expert * bytes, count: bytes)
        }
        let signs = try slice(ins, 0, width * 4)
        let elements = 2304 * width
        let selected = try ids.map { id in
            let i = Int(id)
            return try (codes: slice(p.packed, i, elements / 2),
                        scales: slice(p.scales, i, elements / 32),
                        zeros: slice(zeros, i, elements / 128),
                        signs: slice(outs, i, 2304 * 4))
        }
        func pass(_ pipeline: MTLComputePipelineState) throws -> MTLComputeCommandEncoder {
            guard let encoder = command.makeComputeCommandEncoder() else { throw Failure.allocation }
            encoder.setComputePipelineState(pipeline)
            return encoder
        }
        let simd = MTLSize(width: 32, height: 1, depth: 1)
        let forward = try pass(integer.transform)
        var inverse: UInt32 = 0
        forward.setBytes(&inverse, length: 4, index: 3)
        forward.setBuffer(signs.buffer, offset: signs.offset, index: 1)
        for rank in 0..<(width == 2304 ? 1 : 8) {
            let offset = rank * width * 4
            forward.setBuffer(source, offset: offset, index: 0)
            forward.setBuffer(buffers.input, offset: offset, index: 2)
            forward.dispatchThreadgroups(MTLSize(width: width / 32, height: 1, depth: 1), threadsPerThreadgroup: simd)
        }
        forward.endEncoding()

        let multiply = try pass(integer.affine)
        var columns = UInt32(width), rows: UInt32 = 2304
        multiply.setBytes(&columns, length: 4, index: 3)
        multiply.setBytes(&rows, length: 4, index: 4)
        multiply.setBytes(&rows, length: 4, index: 7)
        for (rank, part) in selected.enumerated() {
            multiply.setBuffer(part.codes.buffer, offset: part.codes.offset, index: 0)
            multiply.setBuffer(buffers.input, offset: width == 2304 ? 0 : rank * width * 4, index: 1)
            multiply.setBuffer(buffers.result, offset: rank * 2304 * 4, index: 2)
            multiply.setBuffer(part.scales.buffer, offset: part.scales.offset, index: 5)
            multiply.setBuffer(part.zeros.buffer, offset: part.zeros.offset, index: 6)
            multiply.dispatchThreadgroups(MTLSize(width: 576, height: 1, depth: 1),
                                          threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        }
        multiply.endEncoding()

        let back = try pass(integer.transform)
        inverse = 1
        back.setBytes(&inverse, length: 4, index: 3)
        for (rank, part) in selected.enumerated() {
            back.setBuffer(buffers.result, offset: rank * 2304 * 4, index: 0)
            back.setBuffer(part.signs.buffer, offset: part.signs.offset, index: 1)
            back.setBuffer(destination, offset: rank * 2304 * 4, index: 2)
            back.dispatchThreadgroups(MTLSize(width: 72, height: 1, depth: 1), threadsPerThreadgroup: simd)
        }
        back.endEncoding()
    }

    func encode(_ layer: Layer, file: MappedWeights, ids: [UInt32], input: MTLBuffer,
                weights: MTLBuffer, command: MTLCommandBuffer,
                scratch: Scratch? = nil) throws -> (MTLBuffer, MTLBuffer) {
        guard ids.count == 8, Set(ids).count == 8, ids.allSatisfy({ $0 < 128 }),
              input.length == 2304 * 4, weights.length == 8 * 4,
              (layer.up.global == nil) == (layer.down.global == nil) else { throw Failure.invalidLayout }
        let storage = try scratch ?? Scratch(command.device, affine: layer.up.global == nil)
        let threads = MTLSize(width: 128, height: 1, depth: 1)
        func project(_ projection: Projection, _ src: MTLBuffer, _ dst: MTLBuffer, width: Int) throws {
            var columns = UInt32(width)
            var count: UInt32 = 2304
            func view(_ start: Int, _ index: Int, _ bytes: Int) throws -> MappedWeights.View {
                guard start >= 0, start <= Int.max - index * bytes else { throw Failure.invalidLayout }
                return try file.expertView(start: start + index * bytes, count: bytes)
            }
            guard let global = projection.global else {
                guard let buffers = storage.rotations else { throw Failure.invalidLayout }
                return try affine(projection, file: file, ids: ids, source: src, destination: dst,
                                  width: width, buffers: buffers, command: command)
            }
            let globals = try view(global, 0, 128 * 4)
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
        return try evaluate(layer, input, weights, command, project, scratch: storage)
    }

    func evaluate(_ layer: Layer, _ input: MTLBuffer, _ weights: MTLBuffer, _ command: MTLCommandBuffer,
                   _ project: (Projection, MTLBuffer, MTLBuffer, Int) throws -> Void,
                   scratch: Scratch? = nil) throws -> (MTLBuffer, MTLBuffer) {
        let buffers = try scratch ?? Scratch(command.device)
        let projected = buffers.projected, hidden = buffers.hidden
        let rows = buffers.rows, output = buffers.output
        let threads = MTLSize(width: 128, height: 1, depth: 1)
        try project(layer.up, input, projected, 2304)
        guard let a = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        a.setComputePipelineState(activate)
        a.setBuffer(projected, offset: 0, index: 0)
        a.setBuffer(hidden, offset: 0, index: 1)
        a.dispatchThreadgroups(MTLSize(width: 72, height: 1, depth: 1), threadsPerThreadgroup: threads)
        a.endEncoding()
        try project(layer.down, hidden, rows, 1152)
        guard let m = command.makeComputeCommandEncoder() else { throw Failure.allocation }
        m.setComputePipelineState(mix)
        m.setBuffer(rows, offset: 0, index: 0)
        m.setBuffer(weights, offset: 0, index: 1)
        m.setBuffer(output, offset: 0, index: 2)
        m.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1), threadsPerThreadgroup: threads)
        m.endEncoding()
        return (rows, output)
    }
}

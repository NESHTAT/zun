import Metal

/// Shared by repeated visits in one command buffer. Full banks are transient
/// bindings, not entries in the retained view cache.
final class IndexedExperts {
    private let file: MappedWeights
    private let library: PipelineCache
    private var banks: [Int: MappedWeights.View] = [:]
    private(set) var bytes = 0
    private(set) var routes = 0
    private typealias Failure = SelectedExperts.Failure

    init(file: MappedWeights, library: PipelineCache) {
        self.file = file
        self.library = library
    }

    private func bank(_ start: Int, _ count: Int) throws -> MappedWeights.View {
        if let view = banks[start] {
            guard view.count == count else { throw Failure.invalidLayout }
            return view
        }
        let view = try file.view(start: start, count: count)
        banks[start] = view
        bytes += view.buffer.length
        return view
    }

    func encode(_ layer: SelectedExperts.Layer, experts: SelectedExperts, ids: MTLBuffer,
                input: MTLBuffer, weights: MTLBuffer, command: MTLCommandBuffer) throws -> MTLBuffer {
        guard ids.length == 32, weights.length == 32, input.length == 9216,
              (layer.up.global == nil) == (layer.down.global == nil) else { throw Failure.invalidLayout }
        func pass(_ name: String) throws -> MTLComputeCommandEncoder {
            let pipeline = try library.pipeline(name)
            guard pipeline.threadExecutionWidth == 32, pipeline.maxTotalThreadsPerThreadgroup >= 128,
                  let encoder = command.makeComputeCommandEncoder() else { throw Failure.unsupported }
            encoder.setComputePipelineState(pipeline)
            return encoder
        }
        func rotate(_ src: MTLBuffer, _ dst: MTLBuffer, _ signs: Int, width: Int, inverse: Bool) throws {
            let view = try bank(signs, width * 4 * (inverse ? 128 : 1))
            let e = try pass("inkling_expert_h32")
            var mode: UInt32 = inverse ? 1 : 0
            e.setBuffer(src, offset: 0, index: 0)
            e.setBuffer(view.buffer, offset: view.offset, index: 1)
            e.setBuffer(dst, offset: 0, index: 2)
            e.setBuffer(ids, offset: 0, index: 3)
            e.setBytes(&mode, length: 4, index: 4)
            e.dispatchThreadgroups(MTLSize(width: width / 32, height: src.length / (width * 4), depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            e.endEncoding()
        }
        func project(_ p: SelectedExperts.Projection, _ src: MTLBuffer, _ dst: MTLBuffer, _ width: Int) throws {
            let elements = 128 * 2304 * width
            let codes = try bank(p.packed, elements / 2)
            let scales = try bank(p.scales, elements / (p.global == nil ? 32 : 16))
            let aux: MappedWeights.View
            let x, y: MTLBuffer
            if let global = p.global {
                guard p.outputSigns == nil else { throw Failure.invalidLayout }
                aux = try bank(global, 128 * 4)
                x = src
                y = dst
            } else {
                guard let zeros = p.zeros, let signs = p.inputSigns, p.outputSigns != nil
                else { throw Failure.invalidLayout }
                aux = try bank(zeros, elements / 128)
                guard let a = command.device.makeBuffer(length: src.length, options: .storageModePrivate),
                      let b = command.device.makeBuffer(length: dst.length, options: .storageModePrivate)
                else { throw Failure.allocation }
                x = a
                y = b
                try rotate(src, x, signs, width: width, inverse: false)
            }
            var columns = UInt32(width)
            let e = try pass(p.global == nil ? "inkling_indexed_int4" : "inkling_indexed_nvfp4")
            e.setBuffer(codes.buffer, offset: codes.offset, index: 0)
            e.setBuffer(x, offset: 0, index: 1)
            e.setBuffer(y, offset: 0, index: 2)
            e.setBytes(&columns, length: 4, index: 3)
            e.setBuffer(ids, offset: 0, index: 4)
            e.setBuffer(scales.buffer, offset: scales.offset, index: 5)
            e.setBuffer(aux.buffer, offset: aux.offset, index: 6)
            e.dispatchThreadgroups(MTLSize(width: 576, height: 8, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            e.endEncoding()
            if let signs = p.outputSigns { try rotate(y, dst, signs, width: 2304, inverse: true) }
        }
        let (_, output) = try experts.evaluate(layer, input, weights, command, project)
        routes += 1
        return output
    }
}

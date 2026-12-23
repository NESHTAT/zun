import Metal

func layerPass(_ name: String, _ library: PipelineCache, _ command: MTLCommandBuffer,
               _ buffers: [MTLBuffer]) throws -> MTLComputeCommandEncoder {
    let pipeline = try library.pipeline(name)
    guard pipeline.threadExecutionWidth == 32, let e = command.makeComputeCommandEncoder()
    else { throw CheckError.invalidDispatch }
    e.setComputePipelineState(pipeline)
    for (index, b) in buffers.enumerated() { e.setBuffer(b, offset: 0, index: index) }
    return e
}

func layerRow(_ device: MTLDevice, scratch: VisitScratch? = nil) throws -> MTLBuffer {
    if let scratch { return try scratch.take(9216) }
    guard let b = device.makeBuffer(length: 2304 * 4, options: .storageModeShared)
    else { throw CheckError.allocation }
    return b
}

func layerNorm(_ input: MTLBuffer, scale: MTLBuffer?, library: PipelineCache,
               command: MTLCommandBuffer, scratch: VisitScratch? = nil) throws -> MTLBuffer {
    guard input.length == 9216, (scale?.length ?? 9216) == 9216 else { throw CheckError.invalidDispatch }
    let dst = try layerRow(command.device, scratch: scratch)
    let e = try layerPass("rms_norm", library, command, [input, scale ?? input, dst])
    var width: UInt32 = 2304
    var epsilon: Float = 1e-6
    var scaled: UInt32 = scale == nil ? 0 : 1
    e.setBytes(&width, length: 4, index: 3)
    e.setBytes(&epsilon, length: 4, index: 4)
    e.setBytes(&scaled, length: 4, index: 5)
    e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                           threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
    e.endEncoding()
    return dst
}

/// Independent rings: the mixer writes before routing, the MLP after expert selection.
final class OutputConv {
    let filter, history: MTLBuffer
    private var next: UInt32 = 0

    init(_ filter: MTLBuffer) throws {
        guard let ring = filter.device.makeBuffer(length: 3 * 9216, options: .storageModePrivate)
        else { throw CheckError.allocation }
        self.filter = filter
        history = ring
    }

    func step(_ input: MTLBuffer, at position: Int, library: PipelineCache,
              command: MTLCommandBuffer) throws -> MTLBuffer {
        guard input.length == 9216, position == Int(next), next < UInt32.max
        else { throw CheckError.invalidDispatch }
        let dst = try layerRow(command.device)
        let e = try layerPass("conv4_step", library, command, [input, filter, dst, history])
        var dynamicFilter: UInt32 = 0
        e.setBytes(&next, length: 4, index: 4)
        e.setBuffer(input, offset: 0, index: 5)
        e.setBytes(&dynamicFilter, length: 4, index: 6)
        e.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        e.endEncoding()
        next += 1
        return dst
    }
}

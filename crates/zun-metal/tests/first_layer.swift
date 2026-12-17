import Metal

struct FirstLayer: Decodable {
    let original: [Float]
    let mixerFilter: [Float]
    let query: [Float]
    let scale: [Float]
    let mlpFilter: [Float]
}

func layerPass(_ name: String, _ library: MTLLibrary, _ command: MTLCommandBuffer,
               _ buffers: [MTLBuffer]) throws -> MTLComputeCommandEncoder {
    guard let fn = library.makeFunction(name: name) else { throw CheckError.invalidDispatch }
    let pipeline = try library.device.makeComputePipelineState(function: fn)
    guard pipeline.threadExecutionWidth == 32, let e = command.makeComputeCommandEncoder()
    else { throw CheckError.invalidDispatch }
    e.setComputePipelineState(pipeline)
    for (index, b) in buffers.enumerated() { e.setBuffer(b, offset: 0, index: index) }
    return e
}

func layerRow(_ device: MTLDevice) throws -> MTLBuffer {
    guard let b = device.makeBuffer(length: 2304 * 4, options: .storageModeShared)
    else { throw CheckError.allocation }
    return b
}

func layerNorm(_ input: MTLBuffer, scale: MTLBuffer?, library: MTLLibrary,
               command: MTLCommandBuffer) throws -> MTLBuffer {
    guard input.length == 9216, (scale?.length ?? 9216) == 9216 else { throw CheckError.invalidDispatch }
    let dst = try layerRow(command.device)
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

struct FirstLayerState {
    let running: MTLBuffer
    let mixed: MTLBuffer
    let normalized: MTLBuffer
    let filter: MTLBuffer

    init(_ layer: FirstLayer, attention: MTLBuffer, library: MTLLibrary, command: MTLCommandBuffer) throws {
        let device = command.device
        func upload(_ data: [Float], _ count: Int) throws -> MTLBuffer {
            guard data.count == count, let b = device.makeBuffer(bytes: data, length: count * 4, options: .storageModeShared)
            else { throw CheckError.invalidDispatch }
            return b
        }
        running = try layerRow(device)
        mixed = try layerRow(device)
        filter = try upload(layer.mlpFilter, 9216)
        let e = try layerPass("inkling_first_read", library, command, [
            upload(layer.original, 2304), attention, upload(layer.mixerFilter, 9216),
            upload(layer.query, 2304), running, mixed
        ])
        e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        e.endEncoding()
        normalized = try layerNorm(mixed, scale: upload(layer.scale, 2304), library: library, command: command)
    }

    func finish(_ mixture: MTLBuffer, library: MTLLibrary, command: MTLCommandBuffer) throws -> MTLBuffer {
        let dst = try layerRow(command.device)
        let e = try layerPass("inkling_first_write", library, command, [running, mixture, filter, dst])
        e.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        e.endEncoding()
        return dst
    }
}

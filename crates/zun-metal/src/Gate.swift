import Metal

struct GateFixture: Decodable {
    let file: MappedWeights.Identity
    let input, left, right: [Float]
    let layout: GateLayout

    func encode(_ weights: MappedWeights, _ library: PipelineCache, _ command: MTLCommandBuffer) throws -> MTLBuffer {
        let device = command.device
        func upload(_ row: [Float]) throws -> MTLBuffer {
            guard row.count == 2304, let b = device.makeBuffer(bytes: row, length: 9216, options: .storageModeShared)
            else { throw CheckError.invalidDispatch }
            return b
        }
        return try layout.encode(weights, library, command, input: upload(input), previous: [upload(left), upload(right)])
    }
}

struct GateLayout: Decodable {
    let query, hidden, message, coefficients: Int

    func encode(_ weights: MappedWeights, _ library: PipelineCache, _ command: MTLCommandBuffer,
                input x: MTLBuffer, previous: [MTLBuffer], scratch: VisitScratch? = nil) throws -> MTLBuffer {
        guard previous.count == 2, previous.allSatisfy({ $0.length == 9216 }), x.length == 9216
        else { throw CheckError.invalidDispatch }
        let device = command.device
        func dispatch(_ encoder: MTLComputeCommandEncoder, rows: Int) {
            encoder.dispatchThreadgroups(MTLSize(width: rows, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            encoder.endEncoding()
        }
        let m = try layerRow(device, scratch: scratch)
        let q = try weights.cachedView(start: query, count: 9216)
        let read = try layerPass("inkling_first_read", library, command, previous)
        read.setBuffer(q.buffer, offset: q.offset, index: 2)
        read.setBuffer(m, offset: 0, index: 3)
        dispatch(read, rows: 1)
        let a = try layerNorm(x, scale: nil, library: library, command: command, scratch: scratch)
        let b = try layerNorm(m, scale: nil, library: library, command: command, scratch: scratch)
        guard let rank = try scratch?.take(256, privateStorage: true)
                ?? device.makeBuffer(length: 64 * 4, options: .storageModePrivate)
        else { throw CheckError.allocation }
        let wx = try weights.cachedView(start: hidden, count: 64 * 2304 * 2)
        let wm = try weights.cachedView(start: message, count: 64 * 2304 * 2)
        let project = try layerPass("inkling_gate_rank", library, command, [a, b])
        project.setBuffer(wx.buffer, offset: wx.offset, index: 2)
        project.setBuffer(wm.buffer, offset: wm.offset, index: 3)
        project.setBuffer(rank, offset: 0, index: 4)
        dispatch(project, rows: 64)
        let out = try layerRow(device, scratch: scratch)
        let fg = try weights.cachedView(start: coefficients, count: 2 * 2304 * 64 * 4)
        let blend = try layerPass("inkling_gate_blend", library, command, [x, m, rank])
        blend.setBuffer(fg.buffer, offset: fg.offset, index: 3)
        blend.setBuffer(out, offset: 0, index: 4)
        dispatch(blend, rows: 2304)
        return out
    }
}

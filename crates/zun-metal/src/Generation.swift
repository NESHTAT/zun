import Metal

struct PrefixLayer: Decodable {
    let layer: Int
    let queries, filter, mlpFilter, query: [Float]
    let scale, head: [Float]?
    let vocabulary: Vocabulary?
    let decodeSteps: Int?
    let prompt: [Int]?
    let chatEOS: UInt32?
    let followUp: [Int]?
    let inputs: [Request.Projection]
    let gates: [GateLayout]
    let mlpGate: GateLayout?
}

// KV and all four convolution rings belong to a visit, not a physical layer.
private struct RouteBuffers {
    let ids, weights: MTLBuffer
    init(_ device: MTLDevice) throws {
        guard let ids = device.makeBuffer(length: 32, options: .storageModeShared),
              let weights = device.makeBuffer(length: 32, options: .storageModeShared)
        else { throw CheckError.allocation }
        self.ids = ids
        self.weights = weights
    }
}

private struct VisitState {
    let attention: SequenceState
    let mixer, mlp: OutputConv
    let route: RouteBuffers
    var second: RouteBuffers?
}

// Immutable residual vectors. The checkpoint loader sources repeated
// physical layers from the same tensors; diagnostic fixtures may differ.
struct ResidualVectors {
    let inputs: [MTLBuffer]
    let query: MTLBuffer
    let scale, head: MTLBuffer?

    static func prepare(_ cases: [Request.Sample], device: MTLDevice,
                        diagnostics: Bool) throws -> [ResidualVectors] {
        var physical: [Int: ResidualVectors] = [:]
        func upload(_ row: [Float]) throws -> MTLBuffer {
            guard row.count == 2304 else { throw CheckError.invalidDispatch }
            guard let buffer = device.makeBuffer(bytes: row, length: 9216, options: .storageModeShared)
            else { throw CheckError.allocation }
            return buffer
        }
        return try cases.map { sample in
            guard let layer = sample.prefix, layer.queries.count % 2304 == 0
            else { throw CheckError.invalidDispatch }
            if !diagnostics, let hit = physical[layer.layer] { return hit }
            let inputs = try stride(from: 0, to: layer.queries.count, by: 2304).map { offset in
                try upload(Array(layer.queries[offset..<(offset + 2304)]))
            }
            let vectors = try ResidualVectors(inputs: inputs, query: upload(layer.query),
                                              scale: layer.scale.map(upload), head: layer.head.map(upload))
            physical[layer.layer] = vectors
            return vectors
        }
    }
}

enum ChatBudget {
    static let turns = 4
    static let input = 64
    static let output = 64

    static func positions(prompt: Int, limit: Int, interactive: Bool) throws -> Int {
        guard (1...input).contains(prompt), (3...output).contains(limit)
        else { throw CheckError.invalidDispatch }
        // Every sampled EOS except the last is consumed on the next turn.
        return prompt + limit - 1 + (interactive ? (turns - 1) * (input + limit) : 0)
    }
}

func inklingPrefix(_ cases: [Request.Sample], library: PipelineCache,
                   queue: MTLCommandQueue, diagnostics: Bool = true,
                   guardStep: () throws -> Void = {}, sampled: (UInt32) throws -> Void = { _ in },
                   nextTurn: (([Float]) throws -> [Int]?)? = nil,
                   didWait: () -> Void = {}, adapter: Adapter? = nil,
                   workspace: VisitScratch? = nil, paired: Bool = false,
                   profile: MetalProfile? = nil) throws -> [[Float]] {
    let device = queue.device
    guard !diagnostics || (workspace == nil && !paired && profile == nil) else { throw CheckError.invalidDispatch }
    guard [6, 18, 30, 42, 48].contains(cases.count), let identity = cases.first?.mapped?.file,
          let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"],
          var token = cases.first?.embedding
    else { throw CheckError.invalidDispatch }
    // Prioritize projections shared by multiple visits over one-off expert
    // slices. No prefetch: a view is created only on its first actual use.
    var seen = Set<Int>()
    var preferred = Set<Int>()
    for sample in cases {
        guard let layer = sample.prefix, let output = sample.mapped, let router = sample.router
        else { throw CheckError.invalidDispatch }
        for p in layer.inputs + [output] where !seen.insert(p.packed).inserted {
            preferred.insert(p.packed)
            preferred.insert(p.scales)
            if let signs = p.signs { preferred.insert(signs) }
            if let signs = p.outputSigns { preferred.insert(signs) }
            preferred.insert(router.matrix)
            preferred.insert(router.bias)
        }
    }
    let indexed = diagnostics && ProcessInfo.processInfo.environment["ZUN_INDEXED_EXPERTS"] == "1"
    let windows = diagnostics && ProcessInfo.processInfo.environment["ZUN_WEIGHT_WINDOWS"] == "1"
    guard !indexed || UInt64(identity.length) <= device.recommendedMaxWorkingSetSize
    else { throw CheckError.allocation }
    let file = try MappedWeights(path: path, expected: identity, device: device,
                                 sessionMapping: !preferred.isEmpty, preferred: preferred, sharedWindows: windows)
    file.timeBindings = profile != nil
    let experts = try SelectedExperts(library: library)
    let embedding = try library.pipeline("inkling_embedding")
    let prompt = cases.last?.prefix?.prompt ?? [token.token]
    let limit = cases.last?.prefix?.decodeSteps ?? 1
    let eos = cases.last?.prefix?.chatEOS
    let followUp = cases.last?.prefix?.followUp
    let budget = try diagnostics ? (eos == nil ? 12 : (followUp == nil ? 32 : 56))
        : ChatBudget.positions(prompt: prompt.count, limit: limit, interactive: nextTurn != nil)
    guard eos == nil || eos == 200006, prompt.first == token.token, prompt.count <= budget,
          (1...(diagnostics ? 12 : ChatBudget.output)).contains(limit),
          prompt.allSatisfy({ (0..<(eos == nil ? 199998 : 200058)).contains($0) })
    else { throw CheckError.invalidDispatch }
    var steps = prompt.count - 1 + limit
    if nextTurn != nil {
        guard !diagnostics, eos != nil, followUp == nil, steps <= budget else { throw CheckError.invalidDispatch }
        steps = budget
    } else if let followUp {
        try validateFollowUp(followUp)
        guard eos != nil else { throw CheckError.invalidDispatch }
        steps += followUp.count + limit
    }
    guard steps <= budget, steps == 1 || (cases.count == 48 && cases.last?.prefix?.vocabulary != nil)
    else { throw CheckError.invalidDispatch }
    var states: [VisitState] = []
    let vectors = try ResidualVectors.prepare(cases, device: device, diagnostics: diagnostics)
    let scratch = try indexed ? nil : SelectedExperts.Scratch(device, affine: cases.count == 48)
    var rows: [[Float]] = []
    var position = 0
    var firstPipelines = 0
    var firstHits = 0
    func turn(_ input: [Int]) throws -> [Float] {
        var ids: [Float] = []
        var tail: MTLCommandBuffer?
        var offset = 0
        while offset < input.count - 1 + limit {
            if offset < input.count { token.token = input[offset] }
            let second = paired && offset + 1 < input.count ? input[offset + 1] : nil
            let width = second == nil ? 1 : 2
            let prefill = offset + width < input.count
            profile?.decoding = offset >= input.count
            try guardStep()
            let check = diagnostics && (position == 0 || (prompt.count == 1 && position == 1))
            let before = file.bufferCount
            let views = file.windowHits
            let (checks, next) = try autoreleasepool {
                try runBatch(cases, library: library, queue: queue, file: file, experts: experts,
                                 vectors: vectors, scratch: scratch,
                                useBanks: indexed, embedding: embedding, token: token, states: &states,
                                 position: position, capacity: steps, check: check, prefill: prefill,
                                 tail: &tail, guardStep: guardStep, didWait: didWait, adapter: adapter,
                                 workspace: workspace, second: second, profile: profile)
            }
            if check {
                let info = "position=\(position) new weight buffers=\(file.bufferCount - before) window hits=\(file.windowHits - views)\n"
                FileHandle.standardError.write(Data(info.utf8))
            }
            position += width
            offset += width
            if position == 1 {
                firstPipelines = library.count
                firstHits = library.hits
            }
            rows.append(contentsOf: checks)
            if prefill { continue }
            guard let next else { break }
            guard next < 200058 else { throw CheckError.execution }
            try sampled(next)
            ids.append(Float(next))
            if let eos {
                if next == eos { break }
            } else if next >= 199998 { break }
            token.token = Int(next)
        }
        guard tail == nil else { throw CheckError.execution }
        return ids
    }
    var ids = try turn(prompt)
    if steps > 1 { rows.append(ids) }
    var suffix = try nextTurn?(ids) ?? followUp
    var completed = 1
    while let followUp = suffix, let eos {
        guard completed < ChatBudget.turns else { throw CheckError.invalidDispatch }
        try validateFollowUp(followUp)
        guard position + followUp.count + limit <= steps else { throw CheckError.invalidDispatch }
        guard ids.last == Float(eos) else { throw CheckError.execution }
        // A sampled token has not yet been consumed by attention. Commit
        // EOS once before the new user header, retaining all visit states.
        ids = try turn([Int(eos)] + followUp)
        guard states.count == 48, states.allSatisfy({ Int($0.attention.position) == position })
        else { throw CheckError.execution }
        completed += 1
        if diagnostics {
            rows.append(ids)
            rows.append([Float(position)])
        }
        suffix = try nextTurn?(ids)
    }
    guard file.retainedBytes <= 256 << 20, file.windowBytes <= 8 << 20 else { throw CheckError.invalidDispatch }
    if !diagnostics { return rows }
    let stats = "pipelines first=\(firstPipelines) additional=\(library.count - firstPipelines) " +
        "pipeline hits first=\(firstHits) later=\(library.hits - firstHits)\n" +
        "mmap calls=\(file.mappingCount) virtual bytes=\(file.mappedBytes) " +
        "Metal buffers=\(file.bufferCount) cumulative bytes=\(file.bufferBytes) " +
        "hits=\(file.hits) reused logical bytes=\(file.reusedBytes) retained bytes=\(file.retainedBytes) window bytes=\(file.windowBytes)\n"
    FileHandle.standardError.write(Data(stats.utf8))
    return rows
}

func validateFollowUp(_ ids: [Int]) throws {
    guard (6...ChatBudget.input).contains(ids.count), ids.starts(with: [200000, 200004]),
          ids.suffix(3).elementsEqual([200010, 200001, 200004]),
          ids.dropFirst(2).dropLast(3).allSatisfy({ (0..<199998).contains($0) })
    else { throw CheckError.invalidDispatch }
}

private func runBatch(_ cases: [Request.Sample], library: PipelineCache, queue: MTLCommandQueue,
                          file: MappedWeights, experts: SelectedExperts, vectors: [ResidualVectors],
                          scratch: SelectedExperts.Scratch?, useBanks: Bool, embedding: MTLComputePipelineState,
                         token: InputEmbedding, states: inout [VisitState], position: Int,
                         capacity: Int, check: Bool, prefill: Bool,
                         tail: inout MTLCommandBuffer?, guardStep: () throws -> Void,
                         didWait: () -> Void, adapter: Adapter?, workspace: VisitScratch?,
                         second: Int?, profile: MetalProfile?) throws -> ([[Float]], UInt32?) {
    let device = queue.device
    let int8 = experts.integer
    guard let identity = cases.first?.mapped?.file else { throw CheckError.invalidDispatch }
    let indexed = useBanks ? IndexedExperts(file: file, library: library) : nil
    var submissions = 0
    func begin() throws -> MTLCommandBuffer {
        profile?.begin(file)
        guard let c = queue.makeCommandBuffer() else { throw CheckError.allocation }
        return c
    }
    func finish(_ c: MTLCommandBuffer, stage: MetalProfile.Stage) throws {
        if let profile {
            let encoded = DispatchTime.now().uptimeNanoseconds
            try profile.collect(nextEncoded: encoded, didWait: didWait)
            try guardStep()
            try profile.submit(stage, c, file, encoded: encoded)
            submissions += 1
            try profile.collect(didWait: didWait)
            return
        }
        try guardStep()
        c.commit()
        c.waitUntilCompleted()
        submissions += 1
        didWait()
        if let error = c.error { throw error }
        guard c.status == .completed else { throw CheckError.execution }
    }
    func complete(_ c: MTLCommandBuffer) throws {
        try finish(c, stage: .vocabulary)
        let perVisit = profile == nil ? 1 : 2
        guard submissions == (useBanks ? 1 : cases.count * perVisit + 1),
              !useBanks || indexed?.routes == cases.count else { throw CheckError.execution }
        if check {
            let stats = "position=\(position) GPU routes=\(indexed?.routes ?? 0) transient bank bytes=\(indexed?.bytes ?? 0) host waits=\(submissions)\n"
            FileHandle.standardError.write(Data(stats.utf8))
        }
    }
    func upload(_ data: [Float], count: Int) throws -> MTLBuffer {
        guard data.count == count, let b = device.makeBuffer(bytes: data, length: count * 4, options: .storageModeShared)
        else { throw CheckError.invalidDispatch }
        return b
    }
    var command = try tail ?? begin()
    tail = nil
    var originals = [try token.encode(file: file, pipeline: embedding, command: command)]
    if let second {
        guard !useBanks, !check, position + 1 < capacity else { throw CheckError.invalidDispatch }
        var other = token
        other.token = second
        originals.append(try other.encode(file: file, pipeline: embedding, command: command))
    }
    func project(_ p: Request.Projection, _ inputs: [Int8Projection.Input], rows: Int,
                 inverse: Bool) throws -> [MTLBuffer] {
        guard let x = inputs.first?.row, p.file == identity, p.rows == rows, let signs = p.signs,
              (p.outputSigns != nil) == inverse else { throw CheckError.invalidDispatch }
        let n = rows * x.length / 4
        let out = try p.outputSigns.map { try file.cachedView(start: $0, count: rows * 4) }
        return try int8.encodeRows(command: command, inputs: inputs, rows: rows,
            codes: file.cachedView(start: p.packed, count: n),
            scales: file.cachedView(start: p.scales, count: n / 32),
            signs: file.cachedView(start: signs, count: x.length), outputSigns: out,
            scratch: workspace)
    }
    var residuals = originals.map { [$0] }
    var messages = originals.map { _ in [MTLBuffer]() }
    func read(_ query: MTLBuffer, blocks: [MTLBuffer], scratch: VisitScratch? = nil) throws -> MTLBuffer {
        let y = try layerRow(device, scratch: scratch)
        guard (2...5).contains(blocks.count) else { throw CheckError.invalidDispatch }
        let pass: MTLComputeCommandEncoder
        if blocks.count == 2 {
            pass = try layerPass("inkling_first_read", library, command, blocks + [query, y])
        } else {
            var count = UInt32(blocks.count)
            let padding = Array(repeating: blocks[0], count: 5 - blocks.count)
            pass = try layerPass("inkling_block_read", library, command, blocks + padding + [query, y])
            pass.setBytes(&count, length: 4, index: 7)
        }
        pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        pass.endEncoding()
        return y
    }
    func update(_ running: MTLBuffer?, _ x: MTLBuffer, _ conv: OutputConv, at position: Int) throws -> MTLBuffer {
        let y = try conv.step(x, at: position, library: library, command: command)
        guard let running else { return y }
        let dst = try layerRow(device)
        let pass = try layerPass("inkling_first_write", library, command, [running, y, dst])
        pass.dispatchThreadgroups(MTLSize(width: 18, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        pass.endEncoding()
        return dst
    }
    var checks: [(MTLBuffer, MTLBuffer, MTLBuffer)] = []
    // Both positions share the layer's causal history, but retain separate
    // residuals, previous-pass messages and routes until the expert passes.
    func prepare(_ i: Int, _ layer: PrefixLayer, lane: Int) throws -> [Int8Projection.Input] {
        var blocks = residuals[lane]
        var previous = messages[lane]
        let id = i >= 42 ? i - 24 : (i < 18 ? i : 6 + (i - 6) % 12)
        if i == 42 { previous.removeAll() }
        if id == 6 && i >= 18 {
            guard blocks.count == 4 else { throw CheckError.invalidDispatch }
            previous = Array(blocks.suffix(2))
            blocks.removeLast(2)
        }
        let rows = i % 6 == 5 ? [6552, 1056, 1056] : [8600]
        guard layer.layer == id, layer.inputs.count == rows.count,
              layer.gates.count == (previous.isEmpty ? 0 : 3),
              (layer.mlpGate == nil) == previous.isEmpty,
              layer.queries.count == (i == 0 ? 0 : rows.count * 2304),
              vectors[i].inputs.count == layer.queries.count / 2304,
              (layer.scale != nil) == (id < 20), (layer.head != nil) == (i == 47)
        else { throw CheckError.invalidDispatch }
        residuals[lane] = blocks
        messages[lane] = previous
        func gatedInput(_ x: MTLBuffer, _ slot: Int) throws -> MTLBuffer {
            let y = try layer.gates[slot].encode(file, library, command, input: x, previous: previous, scratch: workspace)
            return try layerNorm(y, scale: nil, library: library, command: command, scratch: workspace)
        }
        return try layer.inputs.indices.map { j in
            let x: MTLBuffer
            if i != 0 {
                x = try read(vectors[i].inputs[j], blocks: blocks, scratch: workspace)
            } else { x = originals[lane] }
            let normalized = previous.isEmpty
                ? try layerNorm(x, scale: nil, library: library, command: command, scratch: workspace)
                : try gatedInput(x, j)
            var kv: (MTLBuffer, MTLBuffer)?
            if !previous.isEmpty && rows.count == 1 {
                kv = try (gatedInput(x, 1), gatedInput(x, 2))
            }
            return Int8Projection.Input(row: normalized, kv: kv)
        }
    }
    func attend(_ i: Int, _ layer: PrefixLayer, template: Request.Block, inputs: [(MTLBuffer, Int)],
                lane: Int, at position: Int) throws -> MTLBuffer {
        let step = MetalKV.Step(capacity: UInt32(capacity), written: UInt32(position),
                                first: 0, count: UInt32(position + 1))
        let block = Request.Block(stack: 0, stride: 1, position: UInt32(position), step: step,
                                  keyFilter: template.keyFilter, valueFilter: template.valueFilter,
                                  profiles: template.profiles)
        if position == 0 {
            states.append(try VisitState(attention: SequenceState(block, device: device),
                                          mixer: OutputConv(upload(layer.filter, count: 9216)),
                                          mlp: OutputConv(upload(layer.mlpFilter, count: 9216)),
                                           route: RouteBuffers(device)))
        }
        if lane == 1 && states[i].second == nil { states[i].second = try RouteBuffers(device) }
        let state = states[i]
        return try sequenceAttention(block, state: state.attention, results: inputs, library: library,
                                     command: command, scratch: workspace).1
    }
    func route(_ i: Int, _ sample: Request.Sample, layer: PrefixLayer, lane: Int,
               gated: MTLBuffer, attention: MTLBuffer, at position: Int) throws -> MTLBuffer {
        guard let router = sample.router, router.file == identity, (router.signs != nil) == (layer.layer >= 20)
        else { throw CheckError.invalidDispatch }
        var blocks = residuals[lane]
        let previous = messages[lane], state = states[i]
        try adapter?.apply(layer: layer.layer, input: gated, output: attention, command: command)
        let starts = i % 6 == 0
        let mid = try update(starts ? nil : blocks.last, attention, state.mixer, at: position)
        if starts { blocks.append(mid) } else { blocks[blocks.count - 1] = mid }
        var mlpInput = try read(vectors[i].query, blocks: blocks, scratch: workspace)
        if let gate = layer.mlpGate {
            mlpInput = try gate.encode(file, library, command, input: mlpInput, previous: previous, scratch: workspace)
        }
        let normalized = try layerNorm(mlpInput, scale: vectors[i].scale, library: library, command: command)
        let signs = try router.signs.map { try file.cachedView(start: $0, count: 9216) }
        let matrix = try file.cachedView(start: router.matrix, count: 128 * 2304 * 2)
        let bias = try file.cachedView(start: router.bias, count: 512)
        guard let buffers = lane == 0 ? state.route : state.second else { throw CheckError.invalidDispatch }
        let pass = try layerPass("inkling_router", library, command, [])
        pass.setBuffer(matrix.buffer, offset: matrix.offset, index: 0)
        pass.setBuffer(normalized, offset: 0, index: 1)
        pass.setBuffer(buffers.weights, offset: 0, index: 2)
        pass.setBuffer(bias.buffer, offset: bias.offset, index: 3)
        pass.setBuffer(signs?.buffer ?? normalized, offset: signs?.offset ?? 0, index: 4)
        var rotate: UInt32 = signs == nil ? 0 : 1
        pass.setBytes(&rotate, length: 4, index: 5)
        pass.setBuffer(buffers.ids, offset: 0, index: 6)
        pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        pass.endEncoding()
        residuals[lane] = blocks
        return normalized
    }
    for (i, sample) in cases.enumerated() {
        guard let layout = sample.router?.experts, let layer = sample.prefix, let output = sample.mapped,
              let template = sample.block, template.stack == 0, template.position == 0,
              template.stride == 1, template.step.capacity == 1 else { throw CheckError.invalidDispatch }
        workspace?.beginVisit()
        let sources = try originals.indices.map { try prepare(i, layer, lane: $0) }
        let rows = i % 6 == 5 ? [6552, 1056, 1056] : [8600]
        let projected = try layer.inputs.indices.map { j in
            try project(layer.inputs[j], sources.map { $0[j] }, rows: rows[j], inverse: j != 0)
        }
        // Only the dense projections are independent. Advance KV and filter rings in order.
        let gated = try originals.indices.map { lane in
            try attend(i, layer, template: template, inputs: rows.indices.map { (projected[$0][lane], rows[$0]) },
                       lane: lane, at: position + lane)
        }
        let attention = try project(output, gated.map { .init(row: $0, kv: nil) }, rows: 2304, inverse: true)
        let inputs = try originals.indices.map { lane in
            try route(i, sample, layer: layer, lane: lane, gated: gated[lane],
                      attention: attention[lane], at: position + lane)
        }
        if indexed == nil {
            try finish(command, stage: .attention_router)
            command = try begin()
        }
        let state = states[i]
        if inputs.count == 2 { file.beginPair() }
        for (lane, normalized) in inputs.enumerated() {
            if lane == 1 { file.nextLane() }
            guard let buffers = lane == 0 ? state.route : state.second,
                  let mid = residuals[lane].last else { throw CheckError.invalidDispatch }
            let ids = buffers.ids, weights = buffers.weights
            let mixture: MTLBuffer
            if let indexed {
                mixture = try indexed.encode(layout, experts: experts, ids: ids, input: normalized,
                                             weights: weights, command: command)
            } else {
                let selected = Array(UnsafeBufferPointer(start: ids.contents().assumingMemoryBound(to: UInt32.self), count: 8))
                mixture = try experts.encode(layout, file: file, ids: selected, input: normalized,
                                             weights: weights, command: command, scratch: scratch).1
            }
            // Consume each mixture before reusing the serial expert scratch.
            let next = try update(mid, mixture, state.mlp, at: position + lane)
            if check { checks.append((ids, weights, next)) }
            let last = residuals[lane].count - 1
            residuals[lane][last] = next
        }
        if inputs.count == 2 { file.endPair() }
        if let profile {
            let stage: MetalProfile.Stage = layer.layer < 20 ? .nvfp4 : .int4
            let hasConsumer = i + 1 < cases.count || !prefill
            if profile.overlap && hasConsumer {
                let encoded = DispatchTime.now().uptimeNanoseconds
                try guardStep()
                try profile.submit(stage, command, file, encoded: encoded)
                submissions += 1
            } else {
                try finish(command, stage: stage)
            }
            if hasConsumer { command = try begin() }
        }
    }
    // Intermediate prompt positions need only the persistent histories.
    if prefill && !check {
        if profile != nil {
            guard submissions == cases.count * 2 else { throw CheckError.execution }
        } else if useBanks {
            try complete(command)
        } else {
            // The input ID is known. Append the next embedding and first
            // router to this uncommitted final expert pass. Its scratch is
            // reused only after that router's synchronous completion.
            guard submissions == cases.count else { throw CheckError.execution }
            tail = command
        }
        return ([], nil)
    }
    let output = try vectors.last?.head.map { query in
        try layerNorm(read(query, blocks: residuals[originals.count - 1]), scale: nil, library: library, command: command)
    }
    let prediction = try cases.last?.prefix?.vocabulary.map { layout in
        guard let output else { throw CheckError.invalidDispatch }
        return try layout.encode(input: output, file: file, projection: int8, library: library, command: command)
    }
    try complete(command)
    let next = prediction?.1.contents().load(as: UInt32.self)
    if !check { return ([], next) }
    var results = checks.map { ids, weights, row in
        let selected = UnsafeBufferPointer(start: ids.contents().assumingMemoryBound(to: UInt32.self), count: 8)
        var values = selected.map { Float($0) }
        for b in [weights, row] {
            values.append(contentsOf: UnsafeBufferPointer(start: b.contents().assumingMemoryBound(to: Float.self), count: b.length / 4))
        }
        return values
    }
    if let output {
        results.append(Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: Float.self), count: 2304)))
    }
    if let (scores, token) = prediction {
        results.append(Array(UnsafeBufferPointer(start: scores.contents().assumingMemoryBound(to: Float.self), count: 200058)))
        results.append([Float(token.contents().load(as: UInt32.self))])
    }
    return (results, next)
}

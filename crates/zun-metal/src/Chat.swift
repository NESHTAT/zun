import Foundation
import Metal

func emit(_ response: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: response)
    data.append(10)
    FileHandle.standardOutput.write(data)
}

// Rust sends each suffix only after decoding the preceding answer. Keep
// checking telemetry while the user is typing, without submitting GPU work.
func readSuffix(_ request: Request, monitor: InferenceGuard? = nil) throws -> [Int]? {
    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    let deadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
    while DispatchTime.now().uptimeNanoseconds < deadline {
        try monitor?.idleSample()
        let status = poll(&input, 1, 200)
        if status == 0 { continue }
        guard status > 0 else { throw CheckError.execution }
        guard let line = readLine() else { return nil }
        let ids = try JSONDecoder().decode([Int].self, from: Data(line.utf8))
        try validateFollowUp(ids)
        return ids
    }
    return nil
}

func chat() throws {
    guard let line = readLine() else { throw CheckError.invalidDispatch }
    let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
    guard let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"]
    else { throw CheckError.invalidDispatch }
    let memory = InferenceGuard.MemoryGate(stableSwap: request.stableSwap)
    if !request.check { try memory.check() }
    let cases = try Checkpoint(request, path: path).prepare()
    let paired = request.paired == true
    let pairedInt8 = request.pairedInt8 == true
    let overlap = request.overlap == true
    guard !overlap || request.profile == true else { throw CheckError.invalidDispatch }
    guard !pairedInt8 || paired else { throw CheckError.invalidDispatch }
    try request.adapter?.validate()
    if request.check {
        let positions = try ChatBudget.positions(prompt: request.prompt.count, limit: request.limit,
                                                 interactive: request.interactive)
        var result: [String: Any] = ["visits": cases.count, "tensors": request.tensors.count, "positions": positions]
        do {
            try memory.check()
            result["memory"] = "ok"
        } catch {
            result["memory"] = String(describing: error)
        }
        if let adapter = request.adapter { result["lora"] = adapter.scale }
        result["prefill_batches"] = paired ? (request.prompt.count + 1) / 2 : request.prompt.count
        result["paired_int8"] = pairedInt8
        result["profile"] = request.profile == true
        result["overlap"] = overlap
        try emit(result)
        if request.interactive {
            for _ in 1..<ChatBudget.turns {
                guard let ids = try readSuffix(request) else { break }
                try emit(["follow_up_tokens": ids.count])
            }
        }
        return
    }
    let monitor = try InferenceGuard(memory: memory)
    guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
          let queue = device.makeCommandQueue() else { throw CheckError.noDevice }
    guard UInt64(request.file.length) + (3 << 30) <= device.recommendedMaxWorkingSetSize
    else { throw InferenceGuard.Failure.memory }
    var beforeCooldown = DispatchTime.now().uptimeNanoseconds
    try monitor.start()
    var ready = DispatchTime.now().uptimeNanoseconds
    let library = PipelineCache(try device.makeLibrary(source: request.source, options: nil))
    let adapter = try request.adapter.map { try Adapter($0, library: library) }
    let workspace = VisitScratch(device, pairedInt8: pairedInt8)
    let profile = request.profile == true ? MetalProfile(overlap: overlap) : nil
    var beforeHits = 0, beforeAllocations = 0
    var samples: [UInt64] = []
    var waits = 0
    var start = DispatchTime.now().uptimeNanoseconds
    func respond(_ ids: [Float]) throws {
        try memory.check()
        guard (1...request.limit).contains(ids.count), samples.count == ids.count,
              let first = samples.first, let last = samples.last else { throw CheckError.execution }
        var report: [String: Any] = ["ids": ids.map { Int($0) }, "host_waits": waits,
                   "thermal": ["peak_c": monitor.pacing.peak, "pauses": monitor.pacing.pauses,
                               "holds": monitor.pacing.holds, "pause_ms": Double(monitor.pacing.pauseNanos) / 1e6],
                  "paired_int8_dispatches": workspace.pairedDispatches,
                  "visit_scratch": ["hits": workspace.hits - beforeHits,
                                    "allocations": workspace.allocations - beforeAllocations,
                                    "retained_bytes": workspace.bytes],
                  "timing_ms": ["cooldown": Double(ready - beforeCooldown) / 1e6,
                                "library": Double(start - ready) / 1e6,
                                "engine_first_token": Double(first - start) / 1e6,
                                "remaining_tokens": Double(last - first) / 1e6]]
        if let profile {
            report["profile"] = try profile.takeReport(waits: waits)
            report["overlap"] = profile.overlap
        }
        try emit(report)
    }
    var completed = 0
    func followUp(_ ids: [Float]) throws -> [Int]? {
        try respond(ids)
        completed += 1
        guard completed < ChatBudget.turns, ids.last == 200006,
              let suffix = try readSuffix(request, monitor: monitor) else { return nil }
        beforeCooldown = DispatchTime.now().uptimeNanoseconds
        try monitor.start()
        ready = DispatchTime.now().uptimeNanoseconds
        start = ready
        samples.removeAll(keepingCapacity: true)
        waits = 0
        workspace.pairedDispatches = 0
        beforeHits = workspace.hits
        beforeAllocations = workspace.allocations
        return suffix
    }
    let result = try inklingPrefix(cases, library: library, queue: queue,
                                   diagnostics: false, guardStep: monitor.step,
                                   sampled: { id in
                                       try memory.check()
                                       samples.append(DispatchTime.now().uptimeNanoseconds)
                                       if request.stream { try emit(["token": id]) }
                                   },
                                   nextTurn: request.interactive ? followUp : nil,
                                   didWait: { waits += 1 }, adapter: adapter, workspace: workspace,
                                   paired: paired, profile: profile)
    if !request.interactive { try respond(result[0]) }
}

do {
    try chat()
} catch let reason as InferenceGuard.Failure {
    FileHandle.standardOutput.write(Data("{\"guard\":\"\(reason)\"}\n".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data("ZUN Metal: \(error)\n".utf8))
    exit(1)
}

// Deterministic host and GPU timestamps. No Metal device is opened.
enum CheckError: Error { case execution }
struct DispatchTime {
    static var tick: UInt64 = 0
    let uptimeNanoseconds: UInt64
    static func now() -> Self { Self(uptimeNanoseconds: tick * 1_000_000) }
}
final class MappedWeights {
    var bufferCount = 0, bufferBytes = 0, pairHits = 0, pairBytes = 0
    var bindingNanos: UInt64 = 0
}
final class MTLCommandBuffer {
    enum Status { case pending, completed }
    var status = Status.pending
    var error: Error?
    var gpuStartTime = 0.0, gpuEndTime = 0.0
    func commit() { DispatchTime.tick += 1 }
    func waitUntilCompleted() { DispatchTime.tick += 3; status = .completed }
}

func check(_ gpu: (Double, Double), skip: Bool) throws -> [String: Any] {
    let profile = MetalProfile(overlap: true)
    let file = MappedWeights(), command = MTLCommandBuffer()
    command.gpuStartTime = gpu.0 / 1000
    command.gpuEndTime = gpu.1 / 1000
    DispatchTime.tick = 100
    profile.begin(file)
    file.bufferCount += 2
    DispatchTime.tick = 102
    try profile.submit(.nvfp4, command, file, encoded: DispatchTime.now().uptimeNanoseconds)
    DispatchTime.tick = 104
    profile.begin(file)
    file.bufferCount += 7
    DispatchTime.tick = 110
    if skip { command.status = .completed }
    var waits = 0
    try profile.collect(nextEncoded: DispatchTime.now().uptimeNanoseconds) { waits += 1 }
    precondition(waits == (skip ? 0 : 1))
    let report = try profile.takeReport(waits: waits)
    let row = report["prefill.nvfp4"]!
    precondition(row["weight_buffers"] as? Int == 2)
    precondition(row["wait_call_ms"] as? Double == (skip ? 0 : 3))
    precondition(row["skipped_waits"] as? Int == (skip ? 1 : 0))
    let empty = try profile.takeReport(waits: 0)
    precondition(empty.isEmpty)
    return row
}

for (gpu, skip, expected) in [((103.0, 108.0), true, 4.0), ((105, 112), false, 5),
                              ((111, 112), false, 0), ((103, 112), false, 6)] {
    let row = try check(gpu, skip: skip)
    precondition(abs((row["gpu_encode_overlap_ms"] as! Double) - expected) < 1e-8)
}
let invalid = try check((99, 108), skip: true)
precondition(invalid["invalid_clock"] as? Int == 1 && invalid["gpu_encode_overlap_ms"] == nil)
let missing = try check((0, 0), skip: false)
precondition(missing["gpu_ms"] == nil && missing["submit_to_gpu_ms"] == nil)

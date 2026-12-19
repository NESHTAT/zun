import Metal

/// Per-turn counters for deliberately serialized diagnostic submissions.
final class MetalProfile {
    enum Stage: String { case attention_router, nvfp4, int4, vocabulary }
    private struct Totals {
        var commands = 0, buffers = 0, bytes = 0, missing = 0
        var pairHits = 0, pairBytes = 0
        var bindingNanos: UInt64 = 0
        var encode = 0.0, wait = 0.0, gpu = 0.0
    }
    private var totals: [String: Totals] = [:]
    private var start: UInt64 = 0, submitted: UInt64 = 0
    private var buffers = 0, bytes = 0
    private var pairHits = 0, pairBytes = 0
    private var bindingNanos: UInt64 = 0
    var decoding = false

    func begin(_ file: MappedWeights) {
        buffers = file.bufferCount
        bytes = file.bufferBytes
        pairHits = file.pairHits
        pairBytes = file.pairBytes
        bindingNanos = file.bindingNanos
        start = DispatchTime.now().uptimeNanoseconds
    }

    func submit() { submitted = DispatchTime.now().uptimeNanoseconds }

    func finish(_ stage: Stage, _ command: MTLCommandBuffer, _ file: MappedWeights) {
        let end = DispatchTime.now().uptimeNanoseconds
        let key = (decoding ? "decode." : "prefill.") + stage.rawValue
        var row = totals[key] ?? Totals()
        row.commands += 1
        row.buffers += file.bufferCount - buffers
        row.bytes += file.bufferBytes - bytes
        row.pairHits += file.pairHits - pairHits
        row.pairBytes += file.pairBytes - pairBytes
        row.bindingNanos += file.bindingNanos - bindingNanos
        row.encode += Double(submitted - start) / 1e6
        row.wait += Double(end - submitted) / 1e6
        let a = command.gpuStartTime, b = command.gpuEndTime
        if a > 0 && b >= a && b.isFinite { row.gpu += (b - a) * 1000 }
        else { row.missing += 1 }
        totals[key] = row
    }

    func takeReport(waits: Int) throws -> [String: [String: Any]] {
        guard totals.values.reduce(0, { $0 + $1.commands }) == waits else { throw CheckError.execution }
        defer { totals.removeAll(keepingCapacity: true) }
        return totals.mapValues { row in
            var result: [String: Any] = ["commands": row.commands, "weight_buffers": row.buffers,
                "bound_bytes": row.bytes, "host_encode_ms": row.encode, "submit_wait_ms": row.wait,
                "pair_hits": row.pairHits, "pair_bytes": row.pairBytes,
                "make_buffer_ms": Double(row.bindingNanos) / 1e6,
                "missing_gpu_times": row.missing]
            if row.missing == 0 { result["gpu_ms"] = row.gpu }
            return result
        }
    }
}

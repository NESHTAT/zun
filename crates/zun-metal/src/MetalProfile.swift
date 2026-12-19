import Metal

/// One queue and at most one submitted, uncollected command.
final class MetalProfile {
    enum Stage: String { case attention_router, nvfp4, int4, vocabulary }
    private struct Totals {
        var commands = 0, buffers = 0, bytes = 0, missing = 0
        var pairHits = 0, pairBytes = 0
        var bindingNanos: UInt64 = 0
        var encode = 0.0, wait = 0.0, gpu = 0.0
        var commit = 0.0, blocked = 0.0, beforeGPU = 0.0, concurrent = 0.0
        var skipped = 0, invalidClock = 0
    }
    private var totals: [String: Totals] = [:]
    private var start: UInt64 = 0
    private var pending: (key: String, command: MTLCommandBuffer, submit: UInt64, committed: UInt64)?
    let overlap: Bool
    init(overlap: Bool) { self.overlap = overlap }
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

    func submit(_ stage: Stage, _ command: MTLCommandBuffer, _ file: MappedWeights,
                encoded: UInt64) throws {
        guard pending == nil else { throw CheckError.execution }
        let key = (decoding ? "decode." : "prefill.") + stage.rawValue
        var row = totals[key] ?? Totals()
        row.commands += 1
        row.buffers += file.bufferCount - buffers
        row.bytes += file.bufferBytes - bytes
        row.pairHits += file.pairHits - pairHits
        row.pairBytes += file.pairBytes - pairBytes
        row.bindingNanos += file.bindingNanos - bindingNanos
        row.encode += Double(encoded - start) / 1e6
        totals[key] = row
        let submit = DispatchTime.now().uptimeNanoseconds
        command.commit()
        pending = (key, command, submit, DispatchTime.now().uptimeNanoseconds)
    }

    func collect(nextEncoded: UInt64? = nil, didWait: () -> Void) throws {
        guard let (key, command, submit, committed) = pending else { return }
        pending = nil
        guard var row = totals[key] else { throw CheckError.execution }
        let before = DispatchTime.now().uptimeNanoseconds
        let skip = nextEncoded != nil && command.status == .completed
        if !skip { command.waitUntilCompleted() }
        let end = DispatchTime.now().uptimeNanoseconds
        if skip { row.skipped += 1 } else { didWait() }
        if let error = command.error { throw error }
        guard command.status == .completed else { throw CheckError.execution }
        row.commit += Double(committed - submit) / 1e6
        if !skip { row.blocked += Double(end - before) / 1e6 }
        row.wait += Double(end - submit) / 1e6
        let a = command.gpuStartTime, b = command.gpuEndTime
        if a > 0 && b >= a && b.isFinite {
            row.gpu += (b - a) * 1000
            if a >= Double(submit) / 1e9 && b <= Double(end) / 1e9 {
                row.beforeGPU += (a - Double(submit) / 1e9) * 1000
                if let nextEncoded {
                    let left = max(a, Double(start) / 1e9)
                    let right = min(b, Double(nextEncoded) / 1e9)
                    row.concurrent += max(0, right - left) * 1000
                }
            } else { row.invalidClock += 1 }
        } else { row.missing += 1 }
        totals[key] = row
    }

    func takeReport(waits: Int) throws -> [String: [String: Any]] {
        guard pending == nil, totals.values.reduce(0, { $0 + $1.commands - $1.skipped }) == waits
        else { throw CheckError.execution }
        defer { totals.removeAll(keepingCapacity: true) }
        return totals.mapValues { row in
            var result: [String: Any] = ["commands": row.commands, "weight_buffers": row.buffers,
                "bound_bytes": row.bytes, "host_encode_ms": row.encode,
                "commit_ms": row.commit, "wait_call_ms": row.blocked, "skipped_waits": row.skipped,
                "invalid_clock": row.invalidClock,
                "pair_hits": row.pairHits, "pair_bytes": row.pairBytes,
                "make_buffer_ms": Double(row.bindingNanos) / 1e6,
                "missing_gpu_times": row.missing]
            if row.missing == 0 { result["gpu_ms"] = row.gpu }
            result[overlap ? "submit_collect_ms" : "submit_wait_ms"] = row.wait
            if row.missing == 0 && row.invalidClock == 0 {
                result["submit_to_gpu_ms"] = row.beforeGPU
                result["gpu_encode_overlap_ms"] = row.concurrent
            }
            return result
        }
    }
}

import Metal

/// GPU-only intermediates for one serial visit. Never store a residual block,
/// a history, a router output or any buffer that the CPU will read or write.
final class VisitScratch {
    enum Failure: Error { case allocation, budget }
    private final class Bucket {
        var buffers: [MTLBuffer] = []
        var cursor = 0
    }
    private let device: MTLDevice
    private var buckets: [Int: Bucket] = [:]
    private(set) var bytes = 0
    private(set) var allocations = 0
    private(set) var hits = 0
    var pairedDispatches = 0

    let pairedInt8: Bool
    init(_ device: MTLDevice, pairedInt8: Bool = false) {
        self.device = device
        self.pairedInt8 = pairedInt8
    }

    // All consumers of the previous visit must have been encoded first.
    // Encoders are serial, with tracked hazards on a single command queue.
    func beginVisit() {
        for bucket in buckets.values { bucket.cursor = 0 }
    }

    func take(_ length: Int, privateStorage: Bool = false) throws -> MTLBuffer {
        guard length > 0 else { throw Failure.budget }
        let key = privateStorage ? -length : length
        let bucket: Bucket
        if let found = buckets[key] {
            bucket = found
        } else {
            bucket = Bucket()
            buckets[key] = bucket
        }
        if bucket.cursor == bucket.buffers.count {
            guard length <= (1 << 20) - bytes else { throw Failure.budget }
            let mode: MTLResourceOptions = privateStorage ? .storageModePrivate : .storageModeShared
            guard let buffer = device.makeBuffer(length: length, options: [mode, .hazardTrackingModeTracked])
            else { throw Failure.allocation }
            bytes += length
            allocations += 1
            bucket.buffers.append(buffer)
        } else {
            hits += 1
        }
        defer { bucket.cursor += 1 }
        return bucket.buffers[bucket.cursor]
    }
}

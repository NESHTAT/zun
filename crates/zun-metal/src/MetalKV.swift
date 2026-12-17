import Metal

/// Persistent FP32 buffers for a single sequence. Encode each append before
/// the attention pass on the same queue, using Metal's tracked hazards.
final class MetalKV {
    enum Failure: Error { case invalidLayout, allocation, invalidStep }
    struct Step: Decodable {
        let capacity: UInt32
        let written: UInt32
        let first: UInt32
        let count: UInt32
    }

    let keys: MTLBuffer
    let values: MTLBuffer
    let groups: UInt32
    let capacity: UInt32
    private let rowBytes: Int
    private var next: UInt32 = 0
    private var live: UInt32 = 0

    init(device: MTLDevice, groups: UInt32, capacity: UInt32, budget: Int) throws {
        let stride = Int(groups) * 128 * MemoryLayout<Float>.stride
        guard groups > 0, capacity > 0, budget >= 0,
              Int(capacity) <= min(device.maxBufferLength, budget / 2) / stride
        else { throw Failure.invalidLayout }
        let length = Int(capacity) * stride
        guard let k = device.makeBuffer(length: length, options: .storageModePrivate),
              let v = device.makeBuffer(length: length, options: .storageModePrivate)
        else { throw Failure.allocation }
        keys = k
        values = v
        self.groups = groups
        self.capacity = capacity
        rowBytes = stride
    }

    func append(_ step: Step, key: MTLBuffer, value: MTLBuffer, command: MTLCommandBuffer) throws {
        let following = next + 1 == capacity ? 0 : next + 1
        let count = live < capacity ? live + 1 : capacity
        guard step.capacity == capacity, step.written == next, step.count == count,
              step.first == (count == capacity ? following : 0),
              key.length == rowBytes, value.length == rowBytes else { throw Failure.invalidStep }
        guard let blit = command.makeBlitCommandEncoder() else { throw Failure.allocation }
        for (src, dst) in [(key, keys), (value, values)] {
            blit.copy(from: src, sourceOffset: 0, to: dst, destinationOffset: Int(next) * rowBytes, size: rowBytes)
        }
        blit.endEncoding()
        next = following
        live = count
    }
}

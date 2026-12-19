import Foundation

// Two simulated positions read different slices in each page.
func checkWindows(_ device: MTLDevice) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let size = Int(getpagesize())
    let pages = (8 << 20) / size
    var data = Data(count: pages * size + 8)
    for i in 0..<pages {
        data[i * size + 4] = UInt8(truncatingIfNeeded: i)
        data[i * size + 12] = UInt8(truncatingIfNeeded: i + 128)
    }
    data[data.count - 1] = 77
    try data.write(to: url, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: url) }
    var info = stat()
    guard stat(url.path, &info) == 0 else { throw MappedWeights.Failure.fileMismatch }
    let identity = MappedWeights.Identity(device: UInt64(UInt32(bitPattern: info.st_dev)),
                                          inode: info.st_ino, length: data.count)
    func open(_ shared: Bool) throws -> MappedWeights {
        try MappedWeights(path: url.path, expected: identity, device: device,
                          sessionMapping: true, preferred: [-1], sharedWindows: shared)
    }
    for shared in [false, true] {
        let file = try open(shared)
        for position in 0..<2 {
            for i in 0..<pages {
                let view = try file.cachedView(start: i * size + 4 + position * 8, count: 4)
                let byte = view.buffer.contents().load(fromByteOffset: view.offset, as: UInt8.self)
                precondition(byte == UInt8(truncatingIfNeeded: i + position * 128))
            }
        }
        print("shared=\(shared) buffers=\(file.bufferCount) bytes=\(file.bufferBytes) hits=\(file.windowHits) retained=\(file.retainedBytes)")
        precondition(file.bufferCount == (shared ? pages : pages * 2))
        precondition(file.windowHits == (shared ? pages : 0))
        // Full budget: a new window streams without enlarging the cache.
        _ = try file.cachedView(start: pages * size, count: 8)
        precondition(file.retainedBytes == (shared ? 8 << 20 : 0))
    }
    let pair = try open(false)
    pair.beginPair()
    let a = try pair.expertView(start: size - 4, count: 12)
    let b = try pair.expertView(start: size + 12, count: 4)
    pair.nextLane()
    let second = try pair.expertView(start: size + 12, count: 4)
    let first = try pair.expertView(start: size - 4, count: 12)
    let shorter = try pair.expertView(start: size - 4, count: 4)
    precondition(first.buffer === a.buffer && second.buffer === b.buffer && shorter.buffer !== a.buffer)
    precondition(first.offset == size - 4 && pair.pairHits == 2 && pair.pairBytes == size * 3)
    pair.endPair()
    pair.beginPair()
    pair.nextLane()
    let fresh = try pair.expertView(start: size - 4, count: 12)
    precondition(fresh.buffer !== a.buffer && pair.bufferCount == 4 && pair.retainedBytes == 0)
    pair.endPair()
    let file = try open(true)
    let tail = try file.cachedView(start: pages * size, count: 8)
    let crossing = try file.cachedView(start: pages * size - 4, count: 12)
    for view in [tail, crossing] {
        let end = view.offset + view.count - 1
        precondition(view.buffer.contents().load(fromByteOffset: end, as: UInt8.self) == 77)
    }
    for (start, count) in [(pages * size, 9), (1, 4), (-4, 4), (0, 0), (4, Int.max)] {
        do {
            _ = try file.cachedView(start: start, count: count)
            fatalError("invalid view accepted")
        } catch MappedWeights.Failure.invalidRange {}
    }
}

guard let device = MTLCreateSystemDefaultDevice() else { fatalError("Metal unavailable") }
try checkWindows(device)

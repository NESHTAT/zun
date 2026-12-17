import Darwin
import Metal

/// Read-only, page-aligned views of a stable local checkpoint on Apple Silicon.
/// The caller must keep the file unchanged while any view is live.
final class MappedWeights {
    enum Failure: Error { case fileMismatch, invalidRange, mapping, buffer, notShared }

    struct Identity: Decodable, Equatable {
        let device: UInt64
        let inode: UInt64
        let length: Int
    }

    struct View {
        let buffer: MTLBuffer
        let offset: Int
        let count: Int
    }

    // Own the mapping independently of the view cache. In-flight command
    // buffers can outlive the session and must keep the bytes accessible.
    private final class Region {
        let address: UnsafeMutableRawPointer
        let length: Int

        init(fd: Int32, start: Int, length: Int) throws {
            guard let base = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, off_t(start)),
                  base != MAP_FAILED else { throw Failure.mapping }
            self.address = base
            self.length = length
        }

        deinit { munmap(address, length) }
    }

    private let fd: Int32
    private let region: Region?
    private let preferred: Set<Int>
    private let length: Int
    private let device: MTLDevice
    private let windowBudget: Int
    private let page = Int(getpagesize())
    private var windows: [Int: View] = [:]
    private(set) var windowBytes = 0
    private(set) var windowHits = 0
    private var retained: [Int: View] = [:]
    private var exactBytes = 0
    var retainedBytes: Int { exactBytes + windowBytes }
    private(set) var mappingCount = 0
    private(set) var bufferCount = 0
    private(set) var bufferBytes = 0
    private(set) var hits = 0
    private(set) var mappedBytes = 0
    private(set) var reusedBytes = 0

    // Single-encoder session cache. Larger working sets can still stream
    // through view() without pinning every expert for the file's lifetime.
    func cachedView(start: Int, count: Int) throws -> View {
        // Nearby scales, signs and biases share one native page. A
        // crossing range must use its own view, never a partial binding.
        if windowBudget > 0, count <= page {
            try validate(start: start, count: count)
            let base = start - start % page
            let offset = start - base
            if count <= page - offset {
                if let hit = windows[base] {
                    windowHits += 1
                    hits += 1
                    reusedBytes += count
                    return View(buffer: hit.buffer, offset: hit.offset + offset, count: count)
                }
                if page <= windowBudget - windowBytes {
                    let window = try view(start: base, count: min(page, length - base))
                    windows[base] = window
                    windowBytes += window.buffer.length
                    return View(buffer: window.buffer, offset: window.offset + offset, count: count)
                }
            }
        }
        if let hit = retained[start] {
            guard hit.count == count else { throw Failure.invalidRange }
            hits += 1
            reusedBytes += count
            return hit
        }
        let result = try view(start: start, count: count)
        if (preferred.isEmpty || preferred.contains(start)),
           result.buffer.length <= (256 << 20) - windowBudget - exactBytes {
            retained[start] = result
            exactBytes += result.buffer.length
        }
        return result
    }

    init(path: String, expected: Identity, device: MTLDevice,
         sessionMapping: Bool = false, preferred: Set<Int> = [], sharedWindows: Bool = false) throws {
        guard device.hasUnifiedMemory else { throw Failure.notShared }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw Failure.fileMismatch }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              UInt64(UInt32(bitPattern: info.st_dev)) == expected.device,
              info.st_ino == expected.inode, info.st_size == expected.length, expected.length > 0 else {
            close(descriptor)
            throw Failure.fileMismatch
        }
        // Reserve virtual addresses, not a Metal buffer for the whole file.
        // Small standalone checks retain the original slice-only behaviour.
        windowBudget = sharedWindows ? 8 << 20 : 0
        if sessionMapping && expected.length <= Int.max - page {
            let span = ((expected.length + page - 1) / page) * page
            region = try? Region(fd: descriptor, start: 0, length: span)
        } else {
            region = nil
        }
        self.preferred = preferred
        self.fd = descriptor
        self.length = expected.length
        self.device = device
        if let region {
            mappingCount = 1
            mappedBytes = region.length
        }
    }

    deinit { close(fd) }

    private func validate(start: Int, count: Int) throws {
        guard start >= 0, start % 4 == 0, count > 0, start <= length,
              count <= length - start, count <= Int.max - 2 * page else { throw Failure.invalidRange }
    }

    func view(start: Int, count: Int) throws -> View {
        try validate(start: start, count: count)
        let offset = start % page
        let span = ((offset + count + page - 1) / page) * page
        guard span <= device.maxBufferLength else { throw Failure.invalidRange }
        let owner: Region
        let address: UnsafeMutableRawPointer
        if let region {
            owner = region
            address = region.address.advanced(by: start - offset)
        } else {
            owner = try Region(fd: fd, start: start - offset, length: span)
            address = owner.address
            mappingCount += 1
            mappedBytes += span
        }
        guard let buffer = device.makeBuffer(bytesNoCopy: address, length: span,
                                             options: .storageModeShared,
                                             deallocator: { [owner] _, _ in withExtendedLifetime(owner) {} })
        else { throw Failure.buffer }
        guard buffer.contents() == address else { throw Failure.notShared }
        bufferCount += 1
        bufferBytes += span
        return View(buffer: buffer, offset: offset, count: count)
    }
}

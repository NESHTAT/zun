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

    private let fd: Int32
    private let length: Int
    private let device: MTLDevice
    private var retained: [Int: View] = [:]
    private var retainedBytes = 0
    private(set) var mappedBytes = 0
    private(set) var reusedBytes = 0

    // Single-encoder session cache. Larger working sets can still stream
    // through view() without pinning every expert for the file's lifetime.
    func cachedView(start: Int, count: Int) throws -> View {
        if let hit = retained[start] {
            guard hit.count == count else { throw Failure.invalidRange }
            reusedBytes += hit.buffer.length
            return hit
        }
        let result = try view(start: start, count: count)
        if result.buffer.length <= (256 << 20) - retainedBytes {
            retained[start] = result
            retainedBytes += result.buffer.length
        }
        return result
    }

    init(path: String, expected: Identity, device: MTLDevice) throws {
        guard device.hasUnifiedMemory else { throw Failure.notShared }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw Failure.fileMismatch }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              UInt64(UInt32(bitPattern: info.st_dev)) == expected.device,
              info.st_ino == expected.inode, info.st_size == expected.length else {
            close(descriptor)
            throw Failure.fileMismatch
        }
        self.fd = descriptor
        self.length = expected.length
        self.device = device
    }

    deinit { close(fd) }

    func view(start: Int, count: Int) throws -> View {
        let page = Int(getpagesize())
        guard start >= 0, start % 4 == 0, count > 0, start <= length,
              count <= length - start, count <= Int.max - 2 * page else { throw Failure.invalidRange }
        let offset = start % page
        let span = ((offset + count + page - 1) / page) * page
        guard span <= device.maxBufferLength else { throw Failure.invalidRange }
        guard let address = mmap(nil, span, PROT_READ, MAP_PRIVATE, fd, off_t(start - offset)),
              address != MAP_FAILED else { throw Failure.mapping }
        // Metal owns the mapping until the last command referencing it completes.
        guard let buffer = device.makeBuffer(bytesNoCopy: address, length: span,
                                            options: .storageModeShared,
                                            deallocator: { ptr, size in munmap(ptr, size) }) else {
            munmap(address, span)
            throw Failure.buffer
        }
        guard buffer.contents() == address else { throw Failure.notShared }
        mappedBytes += span
        return View(buffer: buffer, offset: offset, count: count)
    }
}

import Darwin
import Foundation

// The server may close stderr early, or another writer may outlive it.
// Only process termination ends the session. All tail access is on queue.
final class ServerDiagnostics: @unchecked Sendable {
    private let queue = DispatchQueue(label: "zun.server.stderr", qos: .utility)
    private let source: DispatchSourceRead
    private var tail = Data()

    private init(_ reader: FileHandle) throws {
        let fd = reader.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw URLError(.cannotOpenFile)
        }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { try? reader.close() }
        source.activate()
    }

    private func drain() {
        guard !source.isCancelled else { return }
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        // Bound each pass even if a surviving writer continuously emits data.
        for _ in 0..<16 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(Int32(source.handle), $0.baseAddress!, $0.count) }
            if count > 0 {
                tail.append(contentsOf: buffer.prefix(count))
                tail = tail.suffix(8192)
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                if count == 0 || errno != EAGAIN { source.cancel() }
                return
            }
        }
    }

    static func launch(_ process: Process, errors: Pipe,
                       exited: @escaping @MainActor @Sendable (Process, String) -> Void) throws {
        let log = try ServerDiagnostics(errors.fileHandleForReading)
        process.standardError = errors
        process.terminationHandler = { finished in
            log.queue.async {
                log.drain()
                log.source.cancel()
                let detail = String(decoding: log.tail, as: UTF8.self)
                Task { @MainActor in exited(finished, detail) }
            }
        }
        do { try process.run() }
        catch {
            process.terminationHandler = nil
            log.source.cancel()
            throw error
        }
    }
}

// Only for short-lived helpers. Keep launch on the caller's actor so that
// stopping an MLX check cannot race the transition from configured to running.
enum DiagnosticReport {
    // Foundation can miss the exit notification while a short-lived helper
    // is exiting. An already cancelled caller must still allow cleanup time.
    static func awaitStop(until deadline: ContinuousClock.Instant,
                          running: @escaping @Sendable () -> Bool) async {
        await Task.detached(priority: .utility) {
            while ContinuousClock.now < deadline && running() {
                try? await Task.sleep(until: min(deadline, .now + .milliseconds(10)), clock: .continuous)
            }
        }.value
    }

    static func run(_ p: Process, limit: Int, timeout: Duration, includeErrors: Bool = false,
                    isolation: isolated (any Actor)? = #isolation) async throws -> Data {
        let pipe = Pipe()
        p.standardOutput = pipe
        if includeErrors { p.standardError = pipe }
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw URLError(.cannotOpenFile)
        }
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + timeout
        try p.run()
        // One extra byte detects overflow even if the worker never closes stdout.
        var buffer = [UInt8](repeating: 0, count: min(limit + 1, 16 * 1024))
        var data = Data()
        do {
            while true {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                let n = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress!, min(bytes.count, limit - data.count + 1))
                }
                if n > 0 {
                    guard n <= limit - data.count else { throw URLError(.dataLengthExceedsMaximum) }
                    data.append(contentsOf: buffer.prefix(n))
                    continue
                }
                if n == 0 && !p.isRunning { break }
                if n < 0 && errno != EAGAIN && errno != EINTR { throw URLError(.cannotDecodeContentData) }
                try await Task.sleep(until: min(deadline, .now + .milliseconds(20)), clock: .continuous)
            }
        } catch {
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                await awaitStop(until: .now + .seconds(2)) { p.isRunning }
            }
            throw error
        }
        try Task.checkCancellation()
        return data
    }
}

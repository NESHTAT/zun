import Darwin
import Foundation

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

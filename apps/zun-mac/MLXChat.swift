import Foundation
import Darwin

@MainActor
final class MLXChat: PipeChat {
    override var maxOutputTokens: Int { min(1024, super.maxOutputTokens) }

    func confirmReady(until deadline: ContinuousClock.Instant,
                      markResident: @MainActor () async -> Void,
                      expire: @escaping @MainActor () -> Void) async throws -> Bool {
        var expired = false
        @MainActor func timeLeft() -> Bool {
            if expired { return false }
            if ContinuousClock.now < deadline { return true }
            expired = true
            expire()
            return false
        }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            _ = timeLeft()
        }
        defer { timer.cancel() }
        do { try await waitReady() }
        catch {
            try Task.checkCancellation()
            guard timeLeft() else { return false }
            throw error
        }
        try Task.checkCancellation()
        guard timeLeft() else { return false }
        await markResident()
        try Task.checkCancellation()
        // The timer may still be queued on the main actor after admission.
        return timeLeft()
    }

    static let museQAD = "Muse-Glimmer-1.5-30B-Uncensored-QAD-Q4-MLX"
    static func inspect(root: URL, name: String) async throws -> Inspection {
        try await Task.detached(priority: .utility) {
            try ModelCLI(directory: root).inspect(name)
        }.value
    }

    static func plan(root: URL, name: String) async throws -> ServerPlan {
        let inspection = try await inspect(root: root, name: name)
        return try plan(inspection: inspection, name: name, free: estimatedFreeRAM())
    }

    static func plan(inspection: Inspection, name: String, free: Int64?) throws -> ServerPlan {
        guard inspection.weights.shards != nil, inspection.weights.bits != nil,
              let estimate = inspection.estimate, let free, free >= 0 else {
            throw ModelCLI.Failure(error: text("Unsupported MLX layout.", "Нет проверенного плана для этой сборки MLX."))
        }
        let muse = ["muse_glimmer", "muse_glimmer_text"].contains(inspection.weights.modelType ?? "")
        let unsupported = muse || inspection.weights.modelType == "qwen4_moe"
        let ok = !unsupported && free >= estimate.totalBytes
        let reason = muse ? text("Choose Muse Glimmer GGUF in Models. This MLX adapter does not support Muse.",
                                 "В «Моделях» выберите Muse Glimmer GGUF. Этот адаптер MLX не поддерживает Muse.")
                          : text("The MLX adapter cannot run Qwen4 with PLE yet.",
                          "Адаптер MLX пока не запускает Qwen4 с PLE.")
        return ServerPlan(status: ok ? "PREFLIGHT_OK" : "BLOCKED", model: name, server: nil,
            memory_estimate: .init(estimated_available_gib: Double(free) / Double(gib),
                scenarios: [.init(context: 4096, budget_gib: Double(estimate.totalBytes) / Double(gib),
                                  margin_gib: Double(free - estimate.totalBytes) / Double(gib))]),
            problems: unsupported ? [reason] : [])
    }

    static var executable: URL? {
        let url = URL(fileURLWithPath: "/Applications/oMLX.app/Contents/Resources/Python/cpython-3.11/bin/python3")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private struct Check: Decodable {
        let checked, inference: Bool
        let template: String
    }

    /// Use the configured child so Studio's Stop action also owns this check.
    func check(_ p: Process, timeout: Duration = .seconds(20)) async throws -> String {
        guard let args = p.arguments, !p.isRunning else { throw URLError(.badURL) }
        p.arguments = args + ["--check"]
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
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
        var buffer = [UInt8](repeating: 0, count: 1025)
        var count = 0
        do {
            while true {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                let n = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress!.advanced(by: count), bytes.count - count)
                }
                if n > 0 {
                    count += n
                    guard count < buffer.count else { throw URLError(.dataLengthExceedsMaximum) }
                    continue
                }
                if n == 0 && !p.isRunning { break }
                if n < 0 && errno != EAGAIN && errno != EINTR { throw URLError(.cannotDecodeContentData) }
                try await Task.sleep(until: min(deadline, .now + .milliseconds(20)), clock: .continuous)
            }
        } catch {
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                await Task.detached(priority: .utility) { p.waitUntilExit() }.value
            }
            throw error
        }
        try Task.checkCancellation()
        guard p.terminationStatus == 0,
              let report = try? JSONDecoder().decode(Check.self, from: Data(buffer.prefix(count))),
              report.checked, !report.inference, ["qwen-text", "runtime"].contains(report.template)
        else {
            throw ModelCLI.Failure(error: text(
                "MLX check failed. Verify the model files, chat template and tokenizer.",
                "Проверка MLX не пройдена. Проверьте файлы модели, шаблон чата и токенизатор."))
        }
        return report.template == "qwen-text"
            ? text("Qwen text template and tokenizer verified.", "Шаблон чата и токенизатор Qwen проверены.")
            : text("MLX metadata verified. Chat template not tested.", "Метаданные MLX проверены. Шаблон чата не тестировался.")
    }

    func configure(_ p: Process, folder: URL) {
        let script = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/mlx_worker.py")
        p.arguments = ["-I", "-S", "-B", "-u", script.path, folder.path]
        attach(p)
    }
}

@MainActor
class PipeChat {
    let context: Int
    var usableContext: Int { context }
    var maxOutputTokens: Int { usableContext - 1 } // At least one prompt token.
    init(context: Int = 4096) { self.context = context }
    var sample: (() async throws -> [String: Float])?
    private(set) var lastBalance: [String: Double]?
    private let input = Pipe()
    private let output = Pipe()
    private var bytes: FileHandle.AsyncBytes.Iterator?
    private nonisolated static let frameLimit = 256 * 1024
    private struct Reply: Decodable {
        let ready: Bool?
        let context: Int?
        let sample: Bool?
        let balance: [String: Double]?
        let delta, error, backend, version: String?
        let prompt_tokens, completion_tokens: Int?

        var handshake: Bool { ready != nil || context != nil || backend != nil || version != nil }
        var usage: Bool { prompt_tokens != nil || completion_tokens != nil || balance != nil }
        var singleEvent: Bool {
            // Never act on one part of a mixed frame and silently discard the rest.
            switch (handshake, sample, delta, error, usage) {
            case (true, nil, nil, nil, false), (false, true, nil, nil, false),
                 (false, nil, .some, nil, false), (false, nil, nil, .some, false),
                 (false, nil, nil, nil, true): return true
            default: return false
            }
        }
    }

    func attach(_ p: Process) {
        p.standardInput = input
        p.standardOutput = output
        p.qualityOfService = .utility
        bytes = output.fileHandleForReading.bytes.makeAsyncIterator()
    }

    // JSON lines end only at LF. Foundation's .lines also splits valid string
    // content at NEL, LS and PS, and returns a partial final line at EOF.
    private nonisolated static func readFrame(_ source: FileHandle.AsyncBytes.Iterator) async throws
        -> (Reply, FileHandle.AsyncBytes.Iterator) {
        var iterator = source
        var frame = Data()
        while let byte = try await iterator.next() {
            if byte == 10 {
                let reply = try JSONDecoder().decode(Reply.self, from: frame)
                guard reply.singleEvent else { throw URLError(.cannotDecodeContentData) }
                return (reply, iterator)
            }
            // A receive-side overflow loses synchronization, unlike a pre-write refusal.
            guard frame.count < frameLimit - 1 else { throw URLError(.cannotDecodeContentData) }
            frame.append(byte)
        }
        throw URLError(.networkConnectionLost)
    }

    private func next() async throws -> Reply {
        guard let source = bytes else { throw URLError(.cannotDecodeContentData) }
        bytes = nil
        let (reply, remainder) = try await Self.readFrame(source)
        bytes = remainder
        return reply
    }

    func waitReady(backend: String? = nil, version: String? = nil, verifyContext: Bool = false) async throws {
        let reply = try await next()
        guard reply.ready == true, !verifyContext || reply.context == context, backend == nil || reply.backend == backend,
              version == nil || reply.version == version else { throw URLError(.cannotDecodeContentData) }
    }

    func send(_ messages: [Message], limit: Int, effort: String? = nil, delta: (String) -> Void) async throws -> Completion.Usage {
        lastBalance = nil
        guard limit > 0, limit <= maxOutputTokens else { throw URLError(.dataLengthExceedsMaximum) }
        struct Request: Encodable { let messages: [Message]; let max_tokens: Int; let reasoning_effort: String? }
        try await write(Request(messages: messages, max_tokens: limit, reasoning_effort: effort))
        return try await receive(limit: limit, delta: delta)
    }

    private func write(_ frame: some Encodable) async throws {
        try Task.checkCancellation()
        // This is newline-delimited JSON, not HTML. Keep slash-heavy input within the wire budget.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var data = try encoder.encode(frame)
        data.append(10)
        guard data.count <= Self.frameLimit else { throw URLError(.dataLengthExceedsMaximum) }
        let writer = input.fileHandleForWriting
        // The detached writer does not inherit cancellation. A late sensor
        // result must not release the worker to compute the next token.
        try Task.checkCancellation()
        try await Task.detached(priority: .utility) { [data] in
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try writer.write(contentsOf: data)
        }.value
    }

    private func receive(limit: Int, delta: (String) -> Void) async throws -> Completion.Usage {
        enum Progress { case waiting, sampling, output }
        var progress = Progress.waiting
        while true {
            let reply = try await next()
            try Task.checkCancellation()
            if reply.sample == true {
                guard let sample else { throw URLError(.cannotDecodeContentData) }
                if progress == .waiting { progress = .sampling }
                do { try await write(try await sample()) }
                catch { try? input.fileHandleForWriting.close(); throw error }
                continue
            }
            if progress == .waiting && reply.error == "context" {
                throw ModelCLI.Failure(error: text("Context exceeds \(context) tokens.", "Контекст превышает \(context) токенов."))
            }
            if let value = reply.delta {
                progress = .output
                delta(value)
                continue
            }
            // Fermion can finish after sampling without yielding a token. Its
            // final frame then carries no timings and leaves the pipe aligned.
            let allowsEmpty = self is FermionSession && progress != .output && reply.balance == nil
            guard let prompt = reply.prompt_tokens, let generated = reply.completion_tokens,
                  ((allowsEmpty ? 0 : 1)...limit).contains(generated), (1...usableContext-limit).contains(prompt)
            else { throw URLError(.cannotDecodeContentData) }
            lastBalance = reply.balance
            var usage = Completion.Usage(prompt_tokens: prompt, completion_tokens: generated, prompt_tokens_details: nil)
            if self is FermionSession, let rate = reply.balance?["decode_tps"] {
                usage.generation_tokens_per_second = .init(rate)
            }
            return usage
        }
    }
}

import Foundation
import Darwin

// One CLI process owns the session. Questions go through stdin, never argv.
@MainActor
final class LocalChat {
    static let turns = 4
    struct Packet: Decodable {
        struct Timing: Decodable {
            let request, cooldown, engine_first_token: Double
        }
        let error, answer, memory, delta: String?
        let reasoning_delta, reasoning_content: String?
        let checked: Bool?
        let prompt_tokens, generated_tokens, tensors, visits, positions, host_waits: Int?
        let timing_ms: Timing?
        struct Thermal: Decodable { let peak_c, pause_ms: Double; let pauses, holds: Int }
        let thermal: Thermal?
        struct Scratch: Decodable { let hits, allocations, retained_bytes: Int }
        let visit_scratch: Scratch?
        let lora_percent: Int?
        let prefill_batches: Int?
    }

    let process = Process()
    let checking: Bool
    let thinking: Bool
    let instruction: String
    private let input = Pipe()
    private let output = Pipe()
    private var onExit: (@MainActor () -> Void)?
    private(set) var submitted = 0

    init(root: URL, model: String, checking: Bool, stableSwap: Bool, limit: Int, thinking: Bool,
         instruction: String, lora: Int?, paired: Bool) {
        self.instruction = instruction
        self.checking = checking
        self.thinking = thinking
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/zun")
        process.arguments = ["chat", model]
        if checking { process.arguments?.append("--check") }
        if !thinking { process.arguments?.append("--interactive") }
        if !checking { process.arguments?.append("--stream") }
        if thinking { process.arguments?.append("--thinking") }
        if stableSwap { process.arguments?.append("--stable-swap") }
        if !instruction.isEmpty { process.arguments?.append("--system-stdin") }
        if paired { process.arguments?.append("--paired") }
        if let lora { process.arguments?.append(contentsOf: ["--lora", String(lora)]) }
        process.arguments?.append(contentsOf: ["--max-tokens", String(limit)])
        process.environment = ["ZUN_MODELS": root.path, "HOME": NSHomeDirectory(),
                               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": NSTemporaryDirectory()]
        process.qualityOfService = .utility
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.completeStop() }
        }
    }

    func submit(_ text: String) throws {
        let writer = input.fileHandleForWriting
        if submitted == 0 {
            guard !instruction.contains(where: \.isNewline), instruction.utf8.count < 4096 else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try process.run()
            if !instruction.isEmpty { try writer.write(contentsOf: Data((instruction + "\n").utf8)) }
        }
        guard submitted < Self.turns, process.isRunning else { throw CocoaError(.fileWriteUnknown) }
        try writer.write(contentsOf: Data((text + "\n").utf8))
        submitted += 1
        if checking || thinking || submitted == Self.turns { try writer.close() }
    }

    func read(_ receive: (Packet) async throws -> Void) async throws {
        var source = output.fileHandleForReading.bytes.makeAsyncIterator()
        while let (packet, remainder) = try await ChatFrame.read(Packet.self, from: source) {
            source = remainder
            if let error = packet.error { throw ModelCLI.Failure(error: error) }
            try await receive(packet)
        }
        let child = process
        // EOF can precede exit or come from a worker that closed both pipes and stalled.
        await DiagnosticReport.awaitStop(until: .now + .seconds(2)) { child.isRunning }
        guard !child.isRunning else { throw URLError(.timedOut) }
        if child.terminationStatus != 0 { throw CocoaError(.fileReadUnknown) }
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        signalChild(SIGTERM)
    }

    func stop(then completion: @escaping @MainActor () -> Void) {
        onExit = completion
        stop()
        guard process.isRunning else { completeStop(); return }
        let child = process
        Task { [weak self] in
            await DiagnosticReport.awaitStop(until: .now + .seconds(2)) { child.isRunning }
            if child.isRunning {
                self?.signalChild(SIGKILL)
                await DiagnosticReport.awaitStop(until: .now + .seconds(2)) { child.isRunning }
            }
            // If exit is still pending, the handler keeps admission closed until it arrives.
            if !child.isRunning { self?.completeStop() }
        }
    }

    private func completeStop() {
        let completion = onExit
        onExit = nil
        completion?()
    }

    private func signalChild(_ signal: Int32) {
        guard process.isRunning else { return }
        // Only signal a private process group led by our own child.
        let pid = process.processIdentifier
        guard pid > 1 else { return }
        if getpgid(pid) == pid { killpg(pid, signal) }
        else { kill(pid, signal) }
    }
}

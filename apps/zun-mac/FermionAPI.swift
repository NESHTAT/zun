import Foundation
import Network

// One HTTP request per connection. Only the explicit "Connect other apps"
// action creates this listener. The worker itself has no network interface.
@MainActor
final class FermionAPI {
    nonisolated static let model = "neutrino-2"
    struct Request: Decodable {
        let model: String
        let messages: [Message]
        let max_tokens: Int?
        let reasoning_effort: String?
        let stream: Bool?
        var limit: Int { max_tokens ?? 512 }
        var effort: String { reasoning_effort ?? "none" }

        static func parse(_ body: Data, context: Int) -> Self? {
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  Set(object.keys).isSubset(of: ["model", "messages", "max_tokens", "reasoning_effort", "stream"]),
                  let turns = object["messages"] as? [[String: String]],
                  turns.allSatisfy({ Set($0.keys) == ["role", "content"] }),
                  let request = try? JSONDecoder().decode(Self.self, from: body),
                  request.model == FermionAPI.model, request.limit > 0, request.limit < FermionSession.usableContext(context),
                  ["none", "low", "high", "xhigh"].contains(request.effort),
                  request.messages.last?.role == "user",
                  request.messages.allSatisfy({ ["user", "assistant"].contains($0.role) && !$0.content.isEmpty })
            else { return nil }
            return request
        }
    }

    enum Failure: Error { case busy, unavailable }
    typealias Generate = @MainActor (Request, @escaping @MainActor (String) -> Void) async throws -> Completion.Usage
    let key = UUID().uuidString + UUID().uuidString
    private let listener: NWListener
    private let context: Int
    private let generate: Generate
    private var clients = [UUID: NWConnection]()
    private var turns = [UUID: Task<Void, Never>]()
    var hasTurn: Bool { !turns.isEmpty }
    private var stopped = false
    private(set) var host = ""

    init(context: Int, generate: @escaping Generate) throws {
        self.context = context
        self.generate = generate
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
    }

    func start(_ changed: @escaping @MainActor (Bool) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    guard let port = self.listener.port else { self.stop(); changed(false); return }
                    self.host = "127.0.0.1:\(port.rawValue)"
                    changed(true)
                case .failed: self.stop(); changed(false)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopped, !self.host.isEmpty, self.clients.count < 12
                else { connection.cancel(); return }
                let id = UUID()
                self.clients[id] = connection
                connection.start(queue: .main)
                self.receive(id, Data())
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                    if self?.turns[id] == nil { self?.close(id) }
                }
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        stopped = true
        listener.cancel()
        for id in Array(clients.keys) { close(id) }
    }

    private func close(_ id: UUID) {
        turns.removeValue(forKey: id)?.cancel()
        clients.removeValue(forKey: id)?.cancel()
    }

    private func receive(_ id: UUID, _ prefix: Data) {
        clients[id]?.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.clients[id] != nil else { return }
                guard let data, !data.isEmpty, error == nil else { self.close(id); return }
                let bytes = prefix + data
                guard let split = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                    if bytes.count > 8192 || done { self.close(id) } else { self.receive(id, bytes) }
                    return
                }
                guard split.upperBound <= 8192, let head = String(data: bytes[..<split.lowerBound], encoding: .utf8)
                else { self.close(id); return }
                let lines = head.components(separatedBy: "\r\n")
                var fields = [String:String]()
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { self.close(id); return }
                    let name = line[..<colon].lowercased()
                    guard fields[name] == nil, !name.contains(where: \.isWhitespace) else { self.close(id); return }
                    fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                guard fields["host"] == self.host, fields["origin"] == nil, fields["transfer-encoding"] == nil,
                      fields["authorization"] == "Bearer " + self.key else { self.fail(id, "401 Unauthorized"); return }
                guard let length = Int(fields["content-length"] ?? "0"), (0...196608).contains(length)
                else { self.fail(id, "413 Payload Too Large"); return }
                let body = bytes[split.upperBound...]
                if body.count < length && !done { self.receive(id, bytes); return }
                guard body.count == length else { self.close(id); return }
                if lines.first == "GET /v1/models HTTP/1.1" {
                    self.json(id, ["object":"list", "data":[["id":Self.model, "object":"model", "context_length":self.context]]])
                    return
                }
                guard lines.first == "POST /v1/chat/completions HTTP/1.1",
                      let request = Request.parse(Data(body), context: self.context)
                else { self.fail(id, "400 Bad Request"); return }
                self.run(id, request)
            }
        }
    }

    private func write(_ id: UUID, _ data: Data, final: Bool) {
        clients[id]?.send(content: data, completion: .contentProcessed { [weak self] error in
            if final || error != nil { Task { @MainActor in self?.close(id) } }
        })
    }

    private func header(_ status: String, _ type: String) -> Data {
        Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
    }

    private func json(_ id: UUID, _ object: [String:Any], status: String = "200 OK") {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { close(id); return }
        write(id, header(status, "application/json") + data, final: true)
    }

    private func fail(_ id: UUID, _ status: String) {
        json(id, ["error":["message":status]], status: status)
    }

    private func run(_ id: UUID, _ request: Request) {
        guard turns.isEmpty else { fail(id, "409 Conflict"); return }
        clients[id]?.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            Task { @MainActor in self?.close(id) }
        }
        turns[id] = Task { [self] in
            guard !Task.isCancelled else { return }
            let stream = request.stream == true
            let created = Int(Date().timeIntervalSince1970)
            var answer = ""
            var started = false
            func packet(_ choice: [String:Any]) -> [String:Any] {
                ["id":"chatcmpl-" + id.uuidString, "model":Self.model, "created":created,
                 "object":stream ? "chat.completion.chunk" : "chat.completion", "choices":[choice]]
            }
            @MainActor func event(_ delta: [String:String], finish: Any = NSNull()) {
                let chunk = packet(["index":0, "delta":delta, "finish_reason":finish])
                guard let data = try? JSONSerialization.data(withJSONObject: chunk) else { return }
                write(id, Data("data: ".utf8) + data + Data("\n\n".utf8), final: false)
            }
            do {
                let usage = try await generate(request) { value in
                    guard !value.isEmpty else { return }
                    guard stream else { answer += value; return }
                    if started { event(["content":value]); return }
                    // Delay HTTP success until visible text, preserving leading code indentation.
                    answer += value
                    guard value.contains(where: { !$0.isWhitespace }) else { return }
                    self.write(id, self.header("200 OK", "text/event-stream"), final: false)
                    event(["role":"assistant"])
                    started = true
                    event(["content":answer])
                    answer = ""
                }
                try Task.checkCancellation()
                guard started || answer.contains(where: { !$0.isWhitespace }) else {
                    fail(id, "502 Bad Gateway")
                    return
                }
                let finish = usage.completion_tokens == request.limit ? "length" : "stop"
                if stream {
                    event([:], finish: finish)
                    write(id, Data("data: [DONE]\n\n".utf8), final: true)
                } else {
                    var result = packet(["index":0, "message":["role":"assistant","content":answer], "finish_reason":finish])
                    result["usage"] = ["prompt_tokens":usage.prompt_tokens,"completion_tokens":usage.completion_tokens,
                                       "total_tokens":usage.prompt_tokens + usage.completion_tokens]
                    json(id, result)
                }
            } catch {
                if started || Task.isCancelled { close(id) }
                else if error is ModelCLI.Failure || (error as? URLError)?.code == .dataLengthExceedsMaximum {
                    fail(id, "400 Bad Request")
                }
                else if case Failure.busy = error { fail(id, "409 Conflict") }
                else { fail(id, "503 Service Unavailable") }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1800) { [weak self] in self?.close(id) }
    }
}

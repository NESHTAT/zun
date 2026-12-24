import AppKit
import Combine
import Network

// A browser is another view of the current Studio conversation. Only the
// menu can create a listener. Past conversations require separate opt-in on Mac.
@MainActor
final class WebChat: ObservableObject {
    let runtime: Runtime
    let catalog: Catalog
    @Published private var listener: NWListener?
    private var key = ""
    private var host = ""
    private var clients: [UUID: NWConnection] = [:]
    private var streams = Set<UUID>()
    private var sending = Set<UUID>()
    private var pending = Set<UUID>()
    private var observation: AnyCancellable?
    private var preferences: AnyCancellable?
    private var historyChanges: AnyCancellable?
    private var historyVersion = UUID()
    private var sharesHistory: Bool { UserDefaults.standard.bool(forKey: "browserChatHistory") }
    enum Destination { case chat, preferences, server }
    var navigate: ((Destination) -> Void)?
    private var submitted: String?
    private var submissionID = ""
    private var retry = false
    var running: Bool { listener != nil }

    init(runtime: Runtime, catalog: Catalog) {
        self.runtime = runtime
        self.catalog = catalog
    }

    func open() {
        if running { launch(); return }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.requiredInterfaceType = .loopback
            let server = try NWListener(using: parameters)
            listener = server
            key = UUID().uuidString + UUID().uuidString
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, server === self.listener, self.clients.count < 24
                    else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, server === self.listener else { return }
                    switch state {
                    case .ready:
                        guard let port = server.port else { self.failed(); return }
                        self.host = "127.0.0.1:\(port.rawValue)"
                        self.launch()
                    case .failed: self.failed()
                    default: break
                    }
                }
            }
            observation = Publishers.Merge3(runtime.objectWillChange, runtime.liveReply.objectWillChange,
                                             catalog.objectWillChange)
                .throttle(for: .milliseconds(40), scheduler: DispatchQueue.main, latest: true)
                .sink { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        if !self.busy, let prompt = self.submitted {
                            self.submitted = nil
                            self.retry = self.runtime.draft == prompt
                            if self.retry { self.runtime.draft = "" }
                        }
                        for id in self.streams { self.publish(id) }
                    }
                }
            historyChanges = runtime.$history.sink { [weak self] _ in
                self?.historyVersion = UUID()
            }
            preferences = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .map { _ in
                    let defaults = UserDefaults.standard
                    return ["appearance", "studioMode", "browserChatHistory"].map { defaults.string(forKey: $0) }
                }.removeDuplicates()
                .sink { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        for id in self.streams { self.publish(id) }
                    }
                }
            server.start(queue: .main)
        } catch { failed() }
    }

    private func launch() {
        guard !host.isEmpty, let url = URL(string: "http://\(host)/#\(key)") else { return }
        if !NSWorkspace.shared.open(url) { failed() }
    }

    private func failed() {
        stop()
        let alert = NSAlert()
        alert.messageText = text("Could not open web chat.", "Не удалось открыть веб-чат.")
        alert.runModal()
    }

    func stop() {
        observation = nil
        historyChanges = nil
        preferences = nil
        submitted = nil
        submissionID = ""
        retry = false
        listener?.cancel()
        listener = nil
        for id in Array(clients.keys) { close(id) }
        key = ""
        host = ""
    }

    private func close(_ id: UUID) {
        streams.remove(id)
        sending.remove(id)
        pending.remove(id)
        clients.removeValue(forKey: id)?.cancel()
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        clients[id] = connection
        connection.start(queue: .main)
        receive(id, Data())
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.streams.contains(id) == false { self?.close(id) }
        }
    }

    private func receive(_ id: UUID, _ prefix: Data) {
        clients[id]?.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.clients[id] != nil else { return }
                guard error == nil, let data, !data.isEmpty, prefix.count + data.count <= 32768
                else { self.close(id); return }
                let bytes = prefix + data
                @MainActor func more() { if done { self.close(id) } else { self.receive(id, bytes) } }
                guard let split = bytes.range(of: Data("\r\n\r\n".utf8)) else { more(); return }
                let lines = String(decoding: bytes[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                var fields = [String:String]()
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { self.close(id); return }
                    let name = line[..<colon].lowercased()
                    guard fields[name] == nil else { self.close(id); return }
                    fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                guard fields["host"] == self.host, fields["transfer-encoding"] == nil,
                      let length = Int(fields["content-length"] ?? "0"), (0...24576).contains(length)
                else { self.close(id); return }
                let body = bytes[split.upperBound...]
                if body.count < length { more(); return }
                guard body.count == length else { self.close(id); return }
                self.handle(id, lines[0], fields, Data(body))
            }
        }
    }

    private func handle(_ id: UUID, _ request: String, _ fields: [String:String], _ body: Data) {
        let assets = ["GET / HTTP/1.1": ("index.html", "text/html; charset=utf-8"),
                      "GET /chat.css HTTP/1.1": ("chat.css", "text/css"),
                      "GET /chat.js HTTP/1.1": ("chat.js", "text/javascript"),
                      "GET /mark.svg HTTP/1.1": ("mark.svg", "image/svg+xml")]
        if let (name, type) = assets[request],
           let url = Bundle.main.resourceURL?.appendingPathComponent("Web").appendingPathComponent(name),
           let data = try? Data(contentsOf: url) {
            // Use the same language as the native app's errors and metrics.
            if name == "index.html", text("en", "ru") == "ru" {
                let page = String(decoding: data, as: UTF8.self)
                    .replacingOccurrences(of: "<html lang=\"en\">", with: "<html lang=\"ru\">")
                reply(id, "200 OK", type, Data(page.utf8))
            } else {
                reply(id, "200 OK", type, data)
            }
            return
        }
        guard request == "POST /chat HTTP/1.1", fields["origin"] == "http://\(host)",
              !key.isEmpty, fields["x-zun"] == key,
              let command = try? JSONDecoder().decode([String:String].self, from: body)
        else { reply(id, "403 Forbidden"); return }
        switch command["action"] {
        case "watch":
            guard streams.count < 4 else { reply(id, "429 Too Many Requests"); return }
            streams.insert(id)
            reply(id, "200 OK", "application/x-ndjson", stream: true)
            clients[id]?.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _,_,_,_ in
                Task { @MainActor in self?.close(id) }
            }
            return
        case "stop" where runtime.pendingQuestion != nil: runtime.stop()
        case "stop" where runtime.asking: runtime.cancelAnswer()
        case "theme":
            guard let value = command["value"], ["system", "dark", "light"].contains(value)
            else { reply(id, "409 Conflict"); return }
            UserDefaults.standard.set(value, forKey: "appearance")
        case "mode":
            guard !busy, catalog.gguf != nil || catalog.mirai, command["selection"] == catalog.selectionID.uuidString,
                  let value = command["value"], let mode = SmartSelect.Mode(rawValue: value)
            else { reply(id, "409 Conflict"); return }
            UserDefaults.standard.set(mode.rawValue, forKey: "studioMode")
        case "history" where sharesHistory:
            let rows = runtime.history.map { ["id": $0.id.uuidString, "title": $0.title, "pinned": $0.isPinned] as [String:Any] }
            guard let data = try? JSONSerialization.data(withJSONObject: rows) else { reply(id, "500 Error"); return }
            reply(id, "200 OK", "application/json", data)
            return
        case "archive" where sharesHistory:
            guard let record = runtime.history.first(where: { $0.id.uuidString == command["value"] }),
                  let data = try? JSONSerialization.data(withJSONObject: record.messages.map {
                      ["role": $0.role, "content": $0.content]
                  }) else { reply(id, "404 Not Found"); return }
            reply(id, "200 OK", "application/json", data)
            return
        case "settings": navigate?(.preferences)
        case "server": navigate?(.server)
        case "library":
            navigate?(.chat)
            catalog.libraryOpen = true
        case "new" where !busy && runtime.draft.isEmpty: runtime.newChat()
        case "thinking":
            guard !catalog.serverMode, runtime.child == nil, !runtime.asking,
                  let value = command["value"], ["on", "off"].contains(value)
            else { reply(id, "409 Conflict"); return }
            runtime.localThinking = value == "on"
        case "limit":
            guard !catalog.serverMode, runtime.child == nil, !runtime.asking, !runtime.localThinking,
                  let n = Int(command["value"] ?? ""), [8, 16, 32, 64].contains(n)
            else { reply(id, "409 Conflict"); return }
            runtime.localLimit = n
        case "send", "check":
            let check = command["action"] == "check"
            guard available, command["selection"] == catalog.selectionID.uuidString,
                  !check || (!catalog.serverMode && runtime.child == nil && runtime.messages.isEmpty),
                  let transaction = command["transaction"], UUID(uuidString: transaction) != nil,
                  transaction != submissionID,
                  let prompt = command["prompt"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prompt.isEmpty, prompt.utf8.count < 4096,
                  runtime.ready || catalog.serverMode || (!prompt.contains(where: \.isNewline) && prompt != "/exit")
            else { reply(id, "409 Conflict"); return }
            submissionID = transaction
            retry = false
            submitted = prompt
            runtime.draft = prompt
            if check {
                runtime.sendLocal(catalog, check: true)
                runtime.draft = ""
            } else { runtime.submitDraft(catalog) }
        default: reply(id, "409 Conflict"); return
        }
        reply(id, "204 No Content")
    }

    private var busy: Bool { runtime.asking || runtime.pendingQuestion != nil }

    private var available: Bool {
        submitted == nil && runtime.draft.isEmpty && runtime.canSubmit(catalog)
    }

    private func reply(_ id: UUID, _ status: String, _ type: String = "text/plain", _ data: Data = Data(),
                       stream: Bool = false) {
        var headers = ["HTTP/1.1 \(status)", "Connection: close", "Content-Type: \(type)",
                       "Cache-Control: no-store", "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff",
                       "Content-Security-Policy: default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; object-src 'none'"]
        if !stream && !status.hasPrefix("204") { headers.append("Content-Length: \(data.count)") }
        let packet = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8) + data
        clients[id]?.send(content: packet, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                if !stream || error != nil { self?.close(id) }
            }
        })
        if stream { publish(id) }
    }

    private func publish(_ id: UUID) {
        guard streams.contains(id), let connection = clients[id] else { return }
        guard sending.insert(id).inserted else { pending.insert(id); return }
        let checking = runtime.local?.checking == true
        let active = runtime.asking && !checking
        let external = catalog.serverMode || (runtime.child != nil && runtime.local == nil)
        let starting = runtime.pendingQuestion != nil
        let defaults = UserDefaults.standard
        let state: [String:Any] = [
            "appearance": defaults.string(forKey: "appearance") ?? "system",
            "historyVersion": sharesHistory ? historyVersion.uuidString : "",
            "saved": runtime.storesHistory,
            "mode": catalog.gguf != nil || catalog.mirai ? (defaults.string(forKey: "studioMode") ?? "auto") : "",
            "activeMode": runtime.activeMode?.rawValue ?? "",
            "messages": runtime.messages.map { ["role": $0.role, "content": $0.content, "reasoning": $0.reasoning] },
            "selection": catalog.selectionID.uuidString, "transaction": submissionID, "retry": retry,
            "busy": busy, "checking": checking, "ready": available, "starting": starting,
            "startable": catalog.serverMode && runtime.canStart(catalog),
            "draft": !busy && !runtime.draft.isEmpty,
            "prompt": active ? runtime.draft : "", "partial": runtime.interrupted,
            "answer": active ? runtime.liveReply.visible : "", "reasoning": active ? runtime.liveReply.reasoning : "",
            "model": external ? (runtime.status.model ?? catalog.serverTitle) :
                (catalog.localModel != nil ? runtime.persona?.name ?? catalog.localTitle : ""),
            "limit": external ? runtime.limit : runtime.replyBudget, "external": external,
            "thinking": !external && runtime.localThinking,
            "adjustable": !external && runtime.child == nil && !busy,
            "requests": runtime.session.requests, "input": runtime.session.prompt, "output": runtime.session.generated,
            "metrics": runtime.turnMetrics.map { ["label": $0.label, "value": $0.value] },
            "check": !external && available && runtime.child == nil && runtime.messages.isEmpty,
            "ended": runtime.child == nil && !runtime.messages.isEmpty,
            "note": starting ? runtime.label : (external ? "" : runtime.localNote), "error": runtime.problem
        ]
        guard var packet = try? JSONSerialization.data(withJSONObject: state) else { close(id); return }
        packet.append(10)
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.sending.remove(id)
                if error != nil { self.close(id) }
                else if self.pending.remove(id) != nil { self.publish(id) }
            }
        })
    }
}

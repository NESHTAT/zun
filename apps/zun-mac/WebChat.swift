import AppKit
import Combine
import Network

// Slow tabs keep only a dirty bit, never an old snapshot containing history.
// The next send must re-evaluate the current sharing preference.
struct BrowserDelivery {
    private var sending = Set<UUID>()
    private var pending = Set<UUID>()

    mutating func begin(_ ids: Set<UUID>) -> Set<UUID> {
        if sending.isEmpty {
            sending = ids
            return ids
        }
        pending.formUnion(ids.intersection(sending))
        let ready = ids.subtracting(sending)
        sending.formUnion(ready)
        return ready
    }

    @discardableResult
    mutating func finish(_ id: UUID) -> Bool {
        sending.remove(id)
        return pending.remove(id) != nil
    }
}

// A browser is another view of the current Studio conversation. Only the
// menu can create a listener. Listing and resuming history requires local opt-in.
@MainActor
final class WebChat: ObservableObject {
    let runtime: Runtime
    let catalog: Catalog
    @Published private var listener: NWListener?
    private var key = ""
    private var host = ""
    private var clients: [UUID: NWConnection] = [:]
    private var streams = Set<UUID>()
    private var delivery = BrowserDelivery()
    private var observation: AnyCancellable?
    private var preferences: AnyCancellable?
    var navigate: ((Page) -> Void)?
    private var profile = ""
    private var hasOMLX = false
    private var hasMetal = false
    private var activeEngine = WorkspaceEngine.metal
    private var loadedEngine: WorkspaceEngine?
    private var contextWindow = 0
    private var engineSignature = ""
    private var profileLocked = true
    private var modelStatus = ""
    private var changingProfile = false
    private var profileRevision = UUID()

    func refreshProfile() async {
        guard !streams.isEmpty, catalog.optimized, !changingProfile else { return }
        let revision = profileRevision
        let value = try? await WorkspaceChat.shared.snapshot()
        guard revision == profileRevision, catalog.optimized, !streams.isEmpty else { return }
        activeEngine = value?.selected ?? WorkspaceEngine(rawValue: WorkspaceEngine.preference) ?? .metal
        let metal = value?.supports(.metal) == true
        let next = activeEngine == .metal && value?.canChangeProfile == true ? value?.mode ?? "" : ""
        let window = value?.context(for: activeEngine) ?? 0
        let supported = value?.supports(.omlx) == true
        let signature = WorkspaceEngine.preference + ":" + WorkspaceEngine.effort + ":" + activeEngine.rawValue
        let locked = value?.busy != false || (value?.waiting ?? 0) > 0
        let status = value?.status ?? "Нет связи"
        if next != profile || locked != profileLocked || status != modelStatus || supported != hasOMLX ||
            metal != hasMetal || signature != engineSignature || window != contextWindow || value?.loadedEngine != loadedEngine {
            loadedEngine = value?.loadedEngine
            contextWindow = window
            hasMetal = metal
            hasOMLX = supported
            engineSignature = signature
            modelStatus = status
            profile = next
            profileLocked = locked
            publish(streams)
        }
    }
    private var sharesHistory: Bool { UserDefaults.standard.bool(forKey: "browserChatHistory") }
    private var appearance: String { UserDefaults.standard.string(forKey: "appearance") ?? "system" }
    private var submitted: String?
    private var submissionID = ""
    private var retry = false
    var running: Bool { listener != nil }
    #if ZUN_WORKSPACE_TEST
    var onLaunch: ((URL) -> Void)?
    var testDelivery: ((UUID, Data) -> Void)?
    private(set) var encodedSnapshots = 0
    func simulateUpdate(_ ids: Set<UUID>) { publish(ids) }
    func simulateCompletion(_ id: UUID) {
        if delivery.finish(id) { publish([id]) }
    }
    #endif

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
                            if self.retry {
                                self.runtime.draft = ""
                                self.runtime.photo = nil
                            }
                        }
                        self.publish(self.streams)
                    }
                }
            preferences = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.publish(self.streams)
                    }
                }
            server.start(queue: .main)
        } catch { failed() }
    }

    private func launch() {
        guard !host.isEmpty, let url = URL(string: "http://\(host)/#\(key)") else { return }
        #if ZUN_WORKSPACE_TEST
        onLaunch?(url)
        #else
        if !NSWorkspace.shared.open(url) { failed() }
        #endif
    }

    private func failed() {
        stop()
        let alert = NSAlert()
        alert.messageText = text("Could not open web chat.", "Не удалось открыть веб-чат.")
        alert.runModal()
    }

    func stop() {
        observation = nil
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
        if streams.isEmpty {
            profileRevision = UUID()
            profile = ""
            hasOMLX = false
            hasMetal = false
            engineSignature = ""
            loadedEngine = nil
            contextWindow = 0
            profileLocked = true
            modelStatus = ""
        }
        delivery.finish(id)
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
                guard error == nil, let data, !data.isEmpty, prefix.count + data.count <= 3 * 1024 * 1024 + 8192
                else { self.close(id); return }
                let bytes = prefix + data
                @MainActor func more() { if done { self.close(id) } else { self.receive(id, bytes) } }
                guard let split = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                    if bytes.count > 8192 { self.close(id) } else { more() }
                    return
                }
                guard split.upperBound <= 8192 else { self.close(id); return }
                let lines = String(decoding: bytes[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                var fields = [String:String]()
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { self.close(id); return }
                    let name = line[..<colon].lowercased()
                    guard fields[name] == nil else { self.close(id); return }
                    fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                let canUpload = self.catalog.optimized && lines[0] == "POST /chat HTTP/1.1" &&
                    !self.key.isEmpty && fields["x-zun"] == self.key && fields["origin"] == "http://\(self.host)"
                let limit = canUpload ? 3 * 1024 * 1024 : 24576
                guard fields["host"] == self.host, fields["transfer-encoding"] == nil,
                      let length = Int(fields["content-length"] ?? "0"), (0...limit).contains(length)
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
                      "GET /Inter.ttf HTTP/1.1": ("Inter.ttf", "font/ttf"),
                      "GET /onyx.svg HTTP/1.1": ("onyx.svg", "image/svg+xml"),
                      "GET /mark.svg HTTP/1.1": ("mark.svg", "image/svg+xml")]
        if let (name, type) = assets[request],
           let url = Bundle.main.resourceURL?.appendingPathComponent("Web").appendingPathComponent(name),
           let data = try? Data(contentsOf: url) {
            reply(id, "200 OK", type, data)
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
            Task { [weak self] in await self?.refreshProfile() }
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
        case "settings": navigate?(.preferences)
        case "control" where catalog.optimized: navigate?(.workspace)
        case "effort" where runtime.usingFermion:
            guard runtime.ready, !busy, !catalog.busy, command["selection"] == catalog.selectionID.uuidString,
                  let value = command["value"], WorkspaceEngine.efforts.contains(value)
            else { reply(id, "409 Conflict"); return }
            runtime.fermionEffort = value
        case "effort" where !catalog.optimized && catalog.mirai:
            guard !busy, !catalog.busy, catalog.progress == nil,
                  command["selection"] == catalog.selectionID.uuidString,
                  let value = command["value"], WorkspaceEngine.efforts.contains(value)
            else { reply(id, "409 Conflict"); return }
            runtime.miraiEffort = value
        case "engine", "effort":
            guard catalog.optimized, !busy, !changingProfile, !profileLocked,
                  command["selection"] == catalog.selectionID.uuidString, let value = command["value"]
            else { reply(id, "409 Conflict"); return }
            if command["action"] == "engine" {
                guard value == "auto" || (value == "metal" && hasMetal) || (value == "omlx" && hasOMLX) else {
                    reply(id, "409 Conflict"); return
                }
                UserDefaults.standard.set(value, forKey: WorkspaceEngine.key)
            } else {
                guard WorkspaceEngine.efforts.contains(value) else { reply(id, "409 Conflict"); return }
                UserDefaults.standard.set(value, forKey: WorkspaceEngine.effortKey)
            }
            Task { [weak self] in await self?.refreshProfile() }
        case "mode" where catalog.hasPowerMode:
            guard !busy, runtime.child == nil, !catalog.busy, catalog.progress == nil,
                  command["selection"] == catalog.selectionID.uuidString,
                  let mode = SmartSelect.Mode.allCases.first(where: { $0.wireName == command["value"] })
            else { reply(id, "409 Conflict"); return }
            SmartSelect.Mode.selected = mode
        case "mode":
            guard catalog.optimized, activeEngine == .metal, WorkspaceEngine.preference != "omlx", !profile.isEmpty, !busy, !changingProfile, !profileLocked,
                  command["selection"] == catalog.selectionID.uuidString,
                  let mode = command["value"], ["auto","quiet","balanced","max"].contains(mode),
                  mode != profile
            else { reply(id, "409 Conflict"); return }
            changingProfile = true
            profileRevision = UUID()
            Task { [weak self] in
                guard let self else { return }
                defer { self.changingProfile = false }
                guard self.clients[id] != nil, self.catalog.optimized, !self.busy else {
                    self.reply(id, "409 Conflict"); return
                }
                do {
                    _ = try await WorkspaceChat.shared.control("mode", parameters: ["mode": mode])
                    self.profile = mode
                    self.reply(id, "204 No Content")
                } catch {
                    self.reply(id, "409 Conflict")
                }
                self.publish(self.streams)
            }
            return
        case "resume":
            guard sharesHistory, catalog.optimized || runtime.ready, runtime.canBranch, available,
                  runtime.interrupted.isEmpty, command["selection"] == catalog.selectionID.uuidString,
                  let record = runtime.history.first(where: { $0.id.uuidString == command["target"] })
            else { reply(id, "409 Conflict"); return }
            runtime.lookupMode = .off
            runtime.resumeChat(record)
        case "library":
            navigate?(.chat)
            catalog.libraryOpen = true
        case "new" where !busy && runtime.editing == nil && runtime.draft.isEmpty && runtime.photo == nil: runtime.newChat()
        case "answer":
            guard !busy, command["selection"] == catalog.selectionID.uuidString,
                  let target = command["target"].flatMap(UUID.init(uuidString:)),
                  let op = command["value"],
                  runtime.answerAction(op, id: target, catalog: catalog, allowHistory: sharesHistory)
            else { reply(id, "409 Conflict"); return }
        case "lookup":
            guard !busy, catalog.optimized, command["selection"] == catalog.selectionID.uuidString,
                  !runtime.importedText, runtime.photo == nil,
                  let mode = WebLookup(rawValue: command["value"] ?? "")
            else { reply(id, "409 Conflict"); return }
            runtime.lookupMode = mode
        case "thinking":
            guard !catalog.optimized, !catalog.serverMode, runtime.child == nil, !runtime.asking,
                  let value = command["value"], ["on", "off"].contains(value)
            else { reply(id, "409 Conflict"); return }
            runtime.localThinking = value == "on"
        case "limit":
            guard !catalog.optimized, !catalog.serverMode, runtime.child == nil, !runtime.asking, !runtime.localThinking,
                  let n = Int(command["value"] ?? ""), [8, 16, 32, 64].contains(n)
            else { reply(id, "409 Conflict"); return }
            runtime.localLimit = n
        case "send", "check":
            let check = command["action"] == "check"
            guard !changingProfile, available, command["selection"] == catalog.selectionID.uuidString,
                  !catalog.optimized || (command["lookup"] ?? "off") == runtime.lookupMode.rawValue,
                  !check || (!catalog.optimized && !catalog.serverMode && runtime.child == nil && runtime.messages.isEmpty),
                  let transaction = command["transaction"], UUID(uuidString: transaction) != nil,
                  transaction != submissionID,
                  let prompt = command["prompt"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prompt.isEmpty, prompt.utf8.count < 4096,
                  catalog.optimized || runtime.ready || catalog.serverMode || (!prompt.contains(where: \.isNewline) && prompt != "/exit")
            else { reply(id, "409 Conflict"); return }
            var picture: ChatPhoto?
            if let jpeg = command["jpeg"] {
                guard catalog.optimized, !check,
                      let photo = try? ChatPhoto(browserJPEG: jpeg, selection: catalog.selectionID)
                else { reply(id, "400 Bad Request"); return }
                picture = photo
            }
            if let target = command["target"], !target.isEmpty {
                guard !check, catalog.optimized || runtime.ready, runtime.canBranch,
                      let question = runtime.messages.first(where: { $0.id.uuidString == target && $0.role == "user" })
                else { reply(id, "409 Conflict"); return }
                runtime.revise(question, again: false, catalog: catalog)
            }
            runtime.photo = picture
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
        submitted == nil && runtime.editing == nil && runtime.photo == nil && runtime.draft.isEmpty && runtime.canSubmit(catalog)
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
        if stream { publish([id]) }
    }

    private func browserMessage(_ message: Message, at index: Int, historyEnabled: Bool) -> [String:Any] {
        var result: [String:Any] = ["role": message.role, "content": message.content,
                                    "reasoning": message.reasoning, "id": message.id.uuidString]
        if message.role == "assistant" {
            let ids = historyEnabled ? runtime.versions(of: message, at: index) : [message.id]
            result["count"] = ids.count
            result["position"] = (ids.firstIndex(of: message.id) ?? 0) + 1
            if let info = message.info {
                result["sources"] = info.sources?.compactMap { source in
                    source.url.map { ["url": $0.absoluteString, "title": source.headline] }
                }
                result["stats"] = info.summary
                result["contextNote"] = info.contextNote
                result["details"] = info.description
                result["image"] = info.image
            }
        }
        return result
    }

    private func publish(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let ready = delivery.begin(ids)
        guard !ready.isEmpty else { return }
        guard let packet = snapshotPacket() else {
            for id in ready { close(id) }
            return
        }
        for id in ready {
            #if ZUN_WORKSPACE_TEST
            if let testDelivery { testDelivery(id, packet); continue }
            #endif
            guard let connection = clients[id] else { close(id); continue }
            connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                Task { @MainActor in
                    guard let self, self.streams.contains(id) else { return }
                    if error != nil { self.close(id) }
                    else if self.delivery.finish(id) { self.publish([id]) }
                }
            })
        }
    }

    private func snapshotPacket() -> Data? {
        #if ZUN_WORKSPACE_TEST
        encodedSnapshots += 1
        #endif
        let checking = runtime.local?.checking == true
        let active = runtime.asking && !checking
        let external = catalog.optimized || catalog.serverMode || (runtime.child != nil && runtime.local == nil)
        let starting = runtime.pendingQuestion != nil
        let historyEnabled = sharesHistory
        let fermion = runtime.usingFermion
        let power = !fermion && catalog.hasPowerMode
        let chats = historyEnabled ? runtime.history.map {
            ["id": $0.id.uuidString, "title": String($0.title.prefix(100))]
        } : []
        var state: [String:Any] = [
            "appearance": appearance, "saved": runtime.storesHistory,
            "historyEnabled": historyEnabled, "chats": chats,
            "canResume": historyEnabled && (catalog.optimized || runtime.ready) && runtime.canBranch && available && runtime.interrupted.isEmpty,
            "messages": runtime.messages.enumerated().map { browserMessage($0.element, at: $0.offset, historyEnabled: historyEnabled) },
            "branchable": catalog.optimized || runtime.ready,
            "selection": catalog.selectionID.uuidString, "transaction": submissionID, "retry": retry,
            "busy": busy, "checking": checking, "ready": available, "starting": starting,
            "startable": !catalog.optimized && catalog.serverMode && runtime.canStart(catalog),
            "vision": catalog.optimized,
            "engine": catalog.optimized ? WorkspaceEngine.preference : "",
            "loadedEngine": fermion && runtime.ready ? "Fermion Metal" : catalog.optimized ? loadedEngine?.title ?? "" : "",
            "plannedEngine": catalog.optimized && contextWindow > 0 ? activeEngine.detail : "",
            "contextWindow": fermion ? (runtime.ready ? runtime.status.context ?? 0 : 0) : catalog.optimized ? contextWindow : 0,
            "effort": fermion ? (runtime.ready ? runtime.fermionEffort : "") :
                catalog.optimized ? WorkspaceEngine.effort : catalog.mirai ? runtime.miraiEffort : "",
            "hasOMLX": catalog.optimized && hasOMLX,
            "hasMetal": catalog.optimized && hasMetal,
            "profile": power ? (runtime.activeMode ?? SmartSelect.Mode.selected).wireName : catalog.optimized ? profile : "",
            "launchProfile": power,
            "modelStatus": catalog.optimized ? modelStatus : "",
            "profileReason": runtime.launchChoice?.reason ?? "",
            "profileLocked": catalog.hasPowerMode ? runtime.child != nil || catalog.busy || catalog.progress != nil : profileLocked,
            "lookup": catalog.optimized ? runtime.lookupMode.rawValue : "",
            "searching": active ? runtime.lookupQuery : "",
            "draft": !busy && (runtime.editing != nil || !runtime.draft.isEmpty || runtime.photo != nil),
            "prompt": active ? runtime.draft : runtime.interruptedPrompt, "partial": runtime.interrupted,
            "answer": active ? runtime.liveReply.visible : "", "reasoning": active ? runtime.liveReply.reasoning : "",
            "model": catalog.optimized ? "Qwen4 35B · A3B" : external ? (runtime.status.model ?? catalog.serverTitle) :
                (catalog.localModel != nil ? runtime.persona?.name ?? catalog.localTitle : ""),
            "limit": fermion ? runtime.limit : catalog.optimized ? 4096 : external ? (runtime.metalTarget(catalog)?.max_tokens ?? runtime.effectiveLimit) : runtime.replyBudget, "external": external,
            "thinking": !external && runtime.localThinking,
            "adjustable": !external && runtime.child == nil && !busy,
            "requests": runtime.session.requests, "input": runtime.session.prompt, "output": runtime.session.generated,
            "metrics": runtime.turnMetrics.map { ["label": $0.label, "value": $0.value] },
            "check": !external && available && runtime.child == nil && runtime.messages.isEmpty,
            "ended": !catalog.optimized && runtime.child == nil && !runtime.messages.isEmpty,
            "note": starting ? runtime.label : (external ? "" : runtime.localNote), "error": runtime.problem
        ]
        if let info = runtime.messages.last(where: { $0.role == "assistant" })?.info {
            var summary: [String:Any] = [:]
            if let rate = info.rate {
                summary["speed"] = info.rateText(rate)
                summary["estimated"] = info.rateEstimated == true
            }
            if let first = info.first { summary["first"] = info.duration(first) }
            if let seconds = info.seconds { summary["total"] = info.duration(seconds) }
            if let output = info.output { summary["output"] = output.formatted() }
            if !summary.isEmpty { state["lastAnswer"] = summary }
        }
        guard var packet = try? JSONSerialization.data(withJSONObject: state) else { return nil }
        packet.append(10)
        return packet
    }
}

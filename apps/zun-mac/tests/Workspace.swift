import SwiftUI
import CryptoKit


@main
enum WorkspaceSmoke {
    @MainActor private static var clickNumber = 1000

    @MainActor static func click(_ window: NSWindow, at point: NSPoint) {
        clickNumber += 1
        let number = clickNumber
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: number, clickCount: 1, pressure: 1)!
        }
        let down = event(.leftMouseDown), up = event(.leftMouseUp)
        // AppKit field editors can track the mouse synchronously inside mouseDown.
        // Queue the release first; deliver it ourselves only if tracking didn't consume it.
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(down)
        // The queue may return a copy of the NSEvent.
        if let next = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false),
           next.windowNumber == up.windowNumber, next.eventNumber == number {
            _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
            window.sendEvent(up)
        }
    }

    @MainActor static func cleanInstall() throws {
        let fs = FileManager.default
        let root = StarterRuntime.parent.deletingLastPathComponent().appendingPathComponent("Models")
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        precondition(!hasWorkspace && !fs.fileExists(atPath: StarterRuntime.parent.path))
        let catalog = Catalog()
        let runtime = Runtime()
        catalog.chatRuntime = runtime
        catalog.useEmptyLibrary(root, available: 16 * gib)
        runtime.draft = "Unsent"
        for changeSelection in [false, true] {
            var data = Data("GGUF".utf8) + Data([3,0,0,0,1]) + Data(repeating: 0, count: 15)
            if changeSelection { data.append(0) }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let asset = InklingSource.Asset(name: "sample.gguf", size: Int64(data.count), hash: digest)
            let variant = GGUFVariant(repo: "example/model", revision: String(repeating: "a", count: 40),
                                      path: asset.name, asset: asset)
            try data.write(to: WeightTransfer.path(root, asset))
            catalog.libraryOpen = true
            catalog.download(variant)
            if changeSelection { catalog.optimized = true }
            let deadline = Date().addingTimeInterval(20)
            while catalog.progress != nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            precondition(catalog.progress == nil && catalog.downloadError.isEmpty, catalog.downloadError)
            precondition(catalog.libraryOpen == changeSelection && catalog.optimized == changeSelection)
            precondition(runtime.draft == "Unsent" && !runtime.asking && runtime.child == nil)
            if !changeSelection {
                try StarterRuntime.verify(StarterRuntime.location.deletingLastPathComponent())
                guard let file = catalog.gguf else { preconditionFailure("Missing selection") }
                precondition(file.id == variant.installed(in: catalog.ggufs)?.id && runtime.canSubmit(catalog))
                for flag in ["--poll", "--poll-batch"] {
                    let args = file.arguments(alias: "fixture", mode: .balance)
                    precondition(args[args.firstIndex(of: flag)! + 1] == "0")
                    precondition(!file.arguments(alias: "fixture", mode: .performance).contains(flag))
                }
            }
        }
        print("Offline setup: bundled runtime, synthetic GGUF, selection and draft OK")
    }

    @MainActor static func main() throws {
        // A modal panel can block the main thread inside sendEvent. Keep the
        // timeout off that thread and identify the last synthetic action in CI.
        let snapshots = ProcessInfo.processInfo.environment["ZUN_WORKSPACE_SNAPSHOTS"] == "1"
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watchdog.setEventHandler {
            FileHandle.standardError.write(Data("Workspace: no progress for 120s\n".utf8))
            _exit(1)
        }
        watchdog.activate()
        defer { watchdog.cancel() }
        func step(_ action: String, line: Int = #line) {
            guard snapshots else { return }
            watchdog.schedule(deadline: .now() + 120)
            FileHandle.standardError.write(Data("Workspace:\(line) \(action)\n".utf8))
        }
        step("startup")
        let app = NSApplication.shared
        if ProcessInfo.processInfo.environment["ZUN_TEST_RUNTIME"] != nil { try cleanInstall() }
        let decoder = JSONDecoder()
        // A slow tab must not hold back the other three or queue every frame.
        var delivery = BrowserDelivery()
        let slow = UUID(), fast: Set<UUID> = [UUID(), UUID(), UUID()]
        let all = fast.union([slow])
        precondition(delivery.begin(all) == all)
        precondition(delivery.begin([]).isEmpty)
        for _ in 0..<20 {
            for id in fast { precondition(!delivery.finish(id)) }
            precondition(delivery.begin(all) == fast)
        }
        precondition(delivery.begin(all).isEmpty)
        precondition(delivery.finish(slow))
        precondition(delivery.begin([slow]) == [slow])
        precondition(!delivery.finish(slow))
        for id in fast { precondition(delivery.finish(id)) }
        precondition(delivery.begin(all) == all)
        func snapshot(_ fields: String, mode: String = "auto") throws -> WorkspaceMenu.Snapshot {
            try decoder.decode(WorkspaceMenu.Snapshot.self, from: Data(("{\"busy\":false,\"mode\":\"\(mode)\",\"free\":20," + fields + "}").utf8))
        }
        let idle = try snapshot("\"ready\":false")
        let blocked = try snapshot("\"ready\":false,\"guard\":\"Защита памяти\"")
        let launch = #""launch_memory":{"available":23622320127,"required":23622320128}"#
        let almost = try snapshot("\"ready\":false,\"guard\":\"1 MiB\"," + launch)
        let loaded = try snapshot("\"ready\":true," + launch)
        precondition(almost.shortNotice != nil && blocked.shortNotice == "Защита памяти" && loaded.shortNotice == nil)
        precondition(almost.launchMemory?.available == 22 * gib - 1 && almost.launchMemory?.required == 22 * gib)
        precondition(!almost.canLoad && loaded.launchMemory == nil && idle.launchMemory == nil)
        let selection = UUID()
        let clock = ContinuousClock.now
        let threshold = Mirai.minimumAvailable
        let examples = [
            LauncherModel(id: "a", name: "Qwen3 8B · Q4_K_M", engine: "GGUF · 16K", symbol: "cube",
                          selected: true, required: 11 * gib + gib / 2) {},
            LauncherModel(id: "b", name: "Qwen4 35B · A3B", engine: "ZUN Metal · 128K", symbol: "cpu",
                          selected: false, required: threshold) {},
            LauncherModel(id: "c", name: "Qwen3 4B", engine: "MLX β · Safetensors", symbol: "cpu", selected: false) {}
        ]
        precondition(examples.filter { $0.matches("  gguf QWEN  ") }.map(\.id) == ["a"])
        precondition(examples.filter { $0.matches("metal") }.map(\.id) == ["b"])
        precondition(examples.filter { $0.matches("mlx gguf") }.isEmpty)
        precondition((processFootprint(getpid()) ?? 0) > 0)
        precondition(processFootprint(-1) == nil && processFootprint(pid_t.max) == nil)
        var wait = LaunchWait(selection: selection, target: almost.launchTarget, required: threshold, now: clock)
        let enoughMemory = #""launch_memory":{"available":23622320128,"required":23622320128}"#
        let warmable = try snapshot("\"ready\":false," + enoughMemory)
        precondition(wait.sample(threshold, selection: selection, eligible: true) == .wait)
        precondition(wait.deferredWarmup(warmable) == nil)
        precondition(wait.sample(threshold - 1, selection: selection, eligible: true) == .wait)
        precondition(wait.sample(threshold, selection: selection, eligible: true) == .wait)
        for invalid in [(nil as Int64?, selection, true), (threshold, UUID(), true), (threshold, selection, false)] {
            var other = wait
            precondition(other.sample(invalid.0, selection: invalid.1, eligible: invalid.2) == .cancel)
        }
        var expired = wait
        precondition(expired.sample(threshold, selection: selection, eligible: true, now: clock + .seconds(900)) == .cancel)
        precondition(wait.sample(threshold, selection: selection, eligible: true) == .launch)
        let plan = wait.deferredWarmup(warmable)!
        let warmupWire = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: plan.parameters)) as! [String:Any]
        let condition = warmupWire["if_idle"] as! [String:Any]
        precondition(warmupWire["model"] as? String == WorkspaceEngine.metal.modelID && warmupWire.count == 2)
        precondition(condition["window"] as? Int == 131072 && condition["mode"] as? String == "auto")
        precondition(wait.deferredWarmup(warmable, now: clock + .seconds(900)) == nil)
        for state in [almost, loaded, idle,
                      try snapshot("\"ready\":false," + enoughMemory, mode: "fast"),
                      try snapshot(#""ready":false,"launch_memory":{"available":23622320128,"required":20401094656}"#),
                      try snapshot("\"ready\":false,\"window\":262144," + enoughMemory),
                      try snapshot("\"ready\":false,\"waiting\":1," + enoughMemory),
                      try snapshot("\"ready\":false,\"guard\":\"thermal\"," + enoughMemory),
                      try snapshot("\"ready\":false,\"limits\":{\"\(WorkspaceEngine.omlx.modelID)\":131072}," + enoughMemory),
                      try snapshot(#""ready":false,"launch_memory":{"available":23622320127,"required":23622320128}"#)] {
            precondition(wait.deferredWarmup(state) == nil)
        }
        let waiting = try snapshot("\"ready\":true,\"waiting\":1")
        let ready = try snapshot("\"ready\":true,\"window\":262144")
        let measured = try snapshot(#""ready":true,"session":{"requests":2,"prompt":20,"completion":52,"measured":2}"#)
        let partial = try snapshot(#""ready":true,"session":{"requests":2,"prompt":20,"completion":10,"measured":1}"#)
        precondition(measured.session?.menuTotals?.generated == 52 && partial.session?.menuTotals == nil)
        precondition(idle.canLoad && !idle.canUnload && idle.contextLabel.contains("128K"))
        precondition(!blocked.canLoad && blocked.guard == "Защита памяти")
        precondition(!waiting.canUnload && ready.canUnload && ready.contextLabel.contains("256K"))
        let mlxID = WorkspaceEngine.omlx.modelID
        let both = WorkspaceChat.ModelList(data: [
            .init(id: WorkspaceEngine.metal.modelID, loaded: false), .init(id: mlxID, loaded: true)
        ])
        precondition(both.resolve("auto") == .omlx && both.resolve("metal") == .metal)
        let metalOnly = WorkspaceChat.ModelList(data: [.init(id: WorkspaceEngine.metal.modelID, loaded: nil)])
        precondition(metalOnly.resolve("omlx") == nil && metalOnly.resolve("auto") == .metal)
        precondition(WorkspaceEngine.resolve("auto", loaded: nil, metal: true, omlx: true) == .metal)
        precondition(WorkspaceEngine.resolve("auto", loaded: nil, metal: false, omlx: true) == .omlx)
        precondition(WorkspaceEngine.omlx.wireEffort("disabled") == "off")
        precondition(WorkspaceEngine.omlx.wireEffort("high") == "high")
        precondition(WorkspaceEngine.metal.wireEffort("disabled") == "disabled")
        let mlxState = try snapshot("\"ready\":true,\"window\":1048576,\"model\":\"\(mlxID)\",\"limits\":{\"\(mlxID)\":262144}")
        precondition(mlxState.supports(.omlx) && mlxState.loadedEngine == .omlx && !idle.supports(.omlx))
        precondition(mlxState.engine(for: "auto") == .omlx && mlxState.engine(for: "metal") == .metal)
        precondition(mlxState.context(for: .omlx) == 262144 && !mlxState.supports(.metal))
        let bounded = try snapshot("\"ready\":false,\"window\":1048576,\"limits\":{\"\(WorkspaceEngine.metal.modelID)\":262144,\"\(mlxID)\":131072}")
        precondition(bounded.engine(for: "auto") == .metal && bounded.supports(.metal))
        precondition(bounded.windows(for: .metal).last == 256 && bounded.context(for: .metal) == 262144)
        precondition(bounded.windows(for: .omlx).last == 128 && bounded.context(for: .omlx) == 131072)
        let metalID = WorkspaceEngine.metal.modelID
        let onMetal = try snapshot("\"ready\":true,\"model\":\"\(metalID)\",\"ram\":19.5")
        let queued = try snapshot("\"ready\":true,\"model\":\"\(metalID)\",\"waiting\":1")
        precondition(onMetal.canChangeProfile && bounded.canChangeProfile && !queued.canChangeProfile)
        precondition(!ready.canChangeProfile && !mlxState.canChangeProfile)
        let unavailable = WorkspaceChat.ModelList(data: [
            .init(id: WorkspaceEngine.metal.modelID, loaded: false, context_length: 0),
            .init(id: mlxID, loaded: false, context_length: 262144)
        ])
        precondition(unavailable.resolve("auto") == .omlx && unavailable.resolve("metal") == nil)
        let budget = WorkspaceChat.Budget(model: mlxID, messages: [Message(role: "user", content: "Demo")])
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(budget)) as! [String:Any]
        precondition(wire["model"] as? String == mlxID)
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        do {
            let studio = Studio()
            func workspaces() -> [NSWindow] {
                app.windows.filter { $0.delegate === studio && $0.title == "ZUN" }
            }
            precondition(!studio.applicationShouldHandleReopen(app, hasVisibleWindows: false))
            precondition(workspaces().isEmpty)
            precondition(app.sendAction(NSSelectorFromString("settings"), to: studio, from: nil))
            guard let first = workspaces().first else { fatalError("Missing workspace") }
            precondition(first.isVisible && !first.isRestorable && !first.isReleasedWhenClosed)
            first.close()
            precondition(!studio.applicationShouldHandleReopen(app, hasVisibleWindows: false))
            precondition(!first.isVisible)
            precondition(app.sendAction(NSSelectorFromString("library"), to: studio, from: nil))
            precondition(workspaces().count == 1 && workspaces().first === first && first.isVisible)
            first.close()
            print("Quiet reopen, first explicit presentation and workspace reuse passed")
        }
        let runtime = Runtime()
        let catalog = Catalog()
        #if ZUN_WORKSPACE_TEST
        do {
            let browser = WebChat(runtime: runtime, catalog: catalog)
            var packets = [UUID: Data]()
            browser.testDelivery = { packets[$0] = $1 }
            let info = AnswerInfo(output: 0, seconds: 2, first: 0.1, rate: 42, rateEstimated: true)
            runtime.messages = [Message(role: "assistant", content: "fixture", info: info)]
            browser.simulateUpdate(all)
            precondition(browser.encodedSnapshots == 1 && packets.count == 4 && Set(packets.values).count == 1)
            let initial = try JSONSerialization.jsonObject(with: packets[slow]!) as! [String: Any]
            let summary = initial["lastAnswer"] as! [String: Any]
            precondition(summary["speed"] as? String == info.rateText(42) && summary["estimated"] as? Bool == true)
            precondition(summary["output"] as? String == "0" && summary["first"] as? String == info.duration(0.1))
            precondition(summary["total"] as? String == info.duration(2))
            runtime.messages = [Message(role: "user", content: "intermediate")]
            browser.simulateUpdate(all)
            runtime.messages = [Message(role: "user", content: "latest")]
            browser.simulateUpdate(all)
            precondition(browser.encodedSnapshots == 1)
            browser.simulateCompletion(slow)
            precondition(browser.encodedSnapshots == 2)
            let data = packets[slow]!
            precondition(data.last == 10)
            let state = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            let messages = state["messages"] as! [[String: Any]]
            precondition(state["lastAnswer"] == nil)
            precondition(messages.count == 1 && messages[0]["content"] as? String == "latest")
            runtime.messages = []
        }
        precondition(!runtime.hasUnfinishedChat)
        do {
            let question = Message(role: "user", content: "q")
            let first = Message(role: "assistant", content: "a")
            let second = Message(role: "assistant", content: "b", family: first.family)
            let followUp = Message(role: "assistant", content: "c")
            let archive = try ChatStorage.encode([
                ChatRecord(messages: [question, second]),
                ChatRecord(messages: [question, first, question, followUp]),
                ChatRecord(messages: [question, first])
            ])
            let restored = try ChatStorage.decode(archive)
            let imported = try ChatStorage.decode(archive)
            let session = Runtime()
            let model = Catalog()
            model.optimized = true
            session.messages = restored[0].messages
            session.history = Array(restored.dropFirst()) + imported
            let current = session.messages[1]
            let tree = BranchTree(answerID: current.id, messages: session.messages, history: session.history)
            precondition(tree.rows.filter(\.current).count == 1)
            precondition(tree.rows.compactMap(\.version) == [1, 2])
            precondition(Set(tree.rows.compactMap(\.record)) == Set(restored.dropFirst().map(\.id)))
            precondition(!session.selectContinuation(imported[1].id, from: current.id, catalog: model))
            session.draft = "keep me"
            precondition(!session.selectContinuation(restored[2].id, from: current.id, catalog: model))
            precondition(session.draft == "keep me" && session.messages[1].id == current.id)
            session.draft = ""
            session.dictating = true
            precondition(!session.selectContinuation(restored[2].id, from: current.id, catalog: model))
            session.dictating = false
            precondition(session.versions(of: current) == [restored[1].messages[1].id, current.id])
            precondition(!session.answerAction("previous", id: current.id, catalog: model, allowHistory: false))
            precondition(session.messages[1].id == current.id)
            precondition(session.answerAction("previous", id: current.id, catalog: model))
            precondition(session.messages.last?.content == "c")
            precondition(session.answerAction("next", id: session.messages[1].id, catalog: model))
            precondition(session.messages[1].id == current.id)
            precondition(session.selectContinuation(restored[2].id, from: current.id, catalog: model))
            precondition(session.messages.count == 2 && session.messages.last?.content == "a")
            precondition(!session.selectContinuation(restored[2].id, from: current.id, catalog: model))
            let roundTrip = try ChatStorage.decode(ChatStorage.encode(session.exportable))
            let reopened = BranchTree(answerID: roundTrip[0].messages[1].id, messages: roundTrip[0].messages,
                                      history: Array(roundTrip.dropFirst()))
            precondition(reopened.rows.filter(\.selectable).count == 3 && reopened.rows.contains { $0.reply == "c" })
            let fork = Message(role: "assistant", content: "d", family: followUp.family)
            let paths = try ChatStorage.decode(ChatStorage.encode([
                ChatRecord(messages: [question, first, question, followUp]),
                ChatRecord(messages: [question, first, question, fork])
            ]))
            precondition(paths[0].messages[1].id == paths[1].messages[1].id)
            precondition(paths[0].messages[3].id != paths[1].messages[3].id)
            session.messages = paths[0].messages
            session.history = [paths[1]]
            let prefix = session.branchSummary(of: session.messages[1])
            precondition(prefix.versions.count == 1 && prefix.fork)
            precondition(session.selectContinuation(paths[1].id, from: session.messages[1].id, catalog: model))
            precondition(session.messages.last?.content == "d" && session.history.first?.messages.last?.content == "c")
            let request = String(decoding: try JSONEncoder().encode(session.messages), as: UTF8.self)
            precondition(!request.contains("rank") && !request.contains("family") && !request.contains("versions"))
            let corrupt = Data(#"[{"messages":[{"role":"user","content":"q"}],"versions":{"0":{"group":0,"rank":0}}}]"#.utf8)
            precondition((try? ChatStorage.decode(corrupt)) == nil)
        }
        runtime.draft = "unsent"
        let quitDocument = LocalDocument()
        func quitAlert() -> NSAlert? { Studio.draftQuitAlert(runtime: runtime, document: quitDocument) }
        precondition(runtime.hasUnfinishedChat && quitAlert() != nil)
        runtime.draft = ""
        runtime.dictating = true
        precondition(runtime.hasUnfinishedChat && quitAlert() != nil)
        runtime.dictating = false
        precondition(runtime.insertExcerpt("excerpt only") && quitAlert() != nil)
        runtime.removeExcerpt()
        runtime.photo = try ChatPhoto(url: Bundle.main.url(forResource: "Fox", withExtension: "png")!, selection: UUID())
        precondition(runtime.draft.isEmpty && runtime.hasUnfinishedChat && quitAlert() != nil)
        runtime.photo = nil
        runtime.messages = [Message(role: "user", content: "unsaved")]
        precondition(runtime.hasUnfinishedChat && quitAlert() == nil)
        runtime.messages = []
        precondition(!runtime.hasUnfinishedChat)
        let qwen = ModelSearch.verified("Qwen4", ggufOnly: false)
        precondition(qwen.count == 1 && qwen[0].mirai && qwen[0].revision == Mirai.revision)
        precondition(ModelSearch.verified("Qwen4", ggufOnly: true).isEmpty)
        precondition(ModelSearch.verified("https://huggingface.co/trymirai/\(Mirai.standard)/tree/" + String(repeating: "a", count: 40), ggufOnly: false).isEmpty)
        let builds = ModelSearch.verified("Qwen3 8B", ggufOnly: true)
        precondition(builds.count == 1 && builds.first?.variant?.asset.name == "Qwen3-8B-Q4_K_M.gguf")
        let item = builds[0]
        let base = "https://huggingface.co/\(item.id)/blob/"
        precondition(ModelSearch.verified(base + item.revision + "/" + item.label, ggufOnly: true).count == 1)
        precondition(ModelSearch.verified(base + item.revision + "/other.gguf", ggufOnly: true).isEmpty)
        precondition(ModelSearch.verified(base + String(repeating: "a", count: 40) + "/" + item.label, ggufOnly: true).isEmpty)
        precondition(ModelSearch.verified("Inkling", ggufOnly: true).isEmpty)
        precondition(!MenuFox.online.isTemplate && !MenuFox.offline.isTemplate)
        let onDemand = WorkspaceChat.Health(service: "zun-workspace", online: true, busy: false, ready: false, openBrowser: nil)
        let stopped = RuntimeStatus(state: "stopped")
        let local = RuntimeStatus(state: "ready", port: 8003)
        func foxState(_ health: WorkspaceChat.Health?, _ state: RuntimeStatus, running: Bool, asking: Bool = false) -> MenuFox.Indicator {
            MenuFox.indicator(health: health, local: state, ready: running, asking: asking, fallback: "idle")
        }
        precondition(foxState(nil, stopped, running: false).port == nil)
        precondition(foxState(onDemand, stopped, running: false).port == 8001)
        precondition(foxState(onDemand, local, running: true).port == 8003)
        precondition(foxState(nil, local, running: true, asking: true).label.contains(":8003"))
        precondition(foxState(nil, local, running: true, asking: true) != foxState(nil, local, running: true))
        precondition(foxState(nil, local, running: false).port == nil)
        precondition(foxState(nil, RuntimeStatus(state: "ready", profile: "MLX"), running: true).port == nil)
        let query = "Какая погода сегодня?"
        precondition(WebLookup.auto.query(query, attached: false) == query)
        precondition(WebLookup.off.query(query, attached: false) == nil)
        precondition(WebLookup.auto.query("Напиши функцию", attached: false) == nil)
        precondition(WebLookup.once.query(query, attached: true) == nil)
        precondition(WebLookup.auto.query(query + "\nДокумент", attached: false) == nil)
        precondition(WebLookup.once.query(String(repeating: "а", count: 401), attached: false) == nil)
        precondition(LookupSource(address: "javascript:alert(1)").url == nil)
        precondition(LookupSource(address: "https://example.org/a").url?.host == "example.org")
        if let folder = ProcessInfo.processInfo.environment["ZUN_MUSE_GGUF_ROOT"] {
            let files = GGUFModel.scan(URL(fileURLWithPath: folder, isDirectory: true))
            guard let muse = GGUFModel.museRelease.installed(in: files) else { fatalError("Missing Muse GGUF") }
            precondition(muse.museGlimmer && muse.title == GGUFModel.museTitle)
            let eco = muse.arguments(alias: "fixture", mode: .eco)
            for flag in ["--poll", "--poll-batch"] {
                precondition(eco[eco.firstIndex(of: flag)! + 1] == "0")
                precondition(!muse.arguments(alias: "fixture", mode: .performance).contains(flag))
            }
            let (tokens, cache, plan) = try muse.preflight(.init())
            precondition(tokens == 4096 && cache == .off)
            print("Muse GGUF preflight (no inference):", plan.status, plan.summary)
        }
        let voice = ChatDictation()
        var draftText = "Начало"
        voice.simulate("Отмена") { draftText += $0 }
        voice.cancel()
        precondition(!voice.active && draftText == "Начало")
        voice.simulate(" текста") { draftText += $0 }
        voice.confirm()
        precondition(!voice.active && draftText == "Начало текста")
        if let port = ProcessInfo.processInfo.environment["ZUN_TEST_PORT"].flatMap(UInt16.init),
           let output = ProcessInfo.processInfo.environment["ZUN_TEST_LINK"] {
            WorkspaceChat.shared.endpoint = URL(string: "http://127.0.0.1:\(port)")!
            catalog.optimized = true
            let browser = WebChat(runtime: runtime, catalog: catalog)
            browser.onLaunch = { url in
                try! url.absoluteString.write(toFile: output, atomically: true, encoding: .utf8)
            }
            runtime.draft = "С Mac"
            let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
                                         bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                         isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            memset(image.bitmapData!, 110, image.bytesPerRow * image.pixelsHigh)
            let photoURL = URL(fileURLWithPath: output).deletingLastPathComponent().appendingPathComponent("fixture.png")
            try image.representation(using: .png, properties: [:])!.write(to: photoURL)
            runtime.photo = try ChatPhoto(url: photoURL, selection: UUID())
            precondition(!runtime.canSubmit(catalog))
            runtime.photo = try ChatPhoto(url: photoURL, selection: catalog.selectionID)
            precondition(runtime.canSubmit(catalog))
            runtime.submitDraft(catalog)
            let deadline = Date().addingTimeInterval(45)
            while runtime.asking && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            precondition(runtime.messages.last?.content == "Привет" && runtime.photo == nil, "Native reply failed")
            UserDefaults.standard.set(true, forKey: "browserChatHistory")
            defer {
                UserDefaults.standard.removeObject(forKey: "browserChatHistory")
                UserDefaults.standard.removeObject(forKey: WorkspaceEngine.effortKey)
            }
            runtime.history = [ChatRecord(messages: [Message(role: "user", content: "Архив"),
                                                     Message(role: "assistant", content: "Старый ответ")])]
            browser.open()
            while (runtime.session.requests < 5 || runtime.asking) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            precondition(runtime.messages.map(\.content) == ["С Mac", "Привет", "Из браузера", "Привет", "Правка", "Привет"])
            precondition(runtime.messages[1].info?.output == 3)
            precondition(runtime.versions(of: runtime.messages[5]).count == 3)
            precondition(runtime.session.requests == 5)
            let saved = try ChatStorage.encode(runtime.exportable)
            let loaded = try JSONDecoder().decode([ChatRecord].self, from: saved)
            precondition(loaded.first?.messages[1].info?.input == 50)
            precondition(!String(decoding: saved, as: UTF8.self).contains("base64"))
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            browser.stop()
            let last = runtime.messages[5].id
            runtime.revise(runtime.messages[4], again: false, catalog: catalog)
            runtime.cancelEdit()
            precondition(runtime.messages[5].id == last && runtime.draft.isEmpty)
            runtime.newChat()
            runtime.resumeChat(runtime.history[0])
            precondition(runtime.messages[5].id == last)
            return
        }
        #endif
        let route = Route()
        let chat = ChatWindow(catalog: catalog, runtime: runtime, route: route) { route.page = $0 }
        let host = NSHostingController(rootView: chat)
        let window = workspaceWindow(host)
        window.setContentSize(NSSize(width: 1000, height: 720))
        window.center()
        window.orderFront(nil)
        let draft = "Unsent · Черновик"
        runtime.draft = draft
        precondition(route.page == .chat)
        var frame = window.frame
        func check(line: Int = #line) {
            step("window check", line: line)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(window.isVisible && window.frame == frame,
                         "Step \(line): expected \(frame), got \(window.frame); visible \(window.isVisible)")
            precondition(runtime.draft == draft && runtime.child == nil && !runtime.asking)
            precondition(catalog.progress == nil && window.attachedSheet == nil)
        }
        check()
        for action in QuickAction.allCases {
            let result = action.prepare(draft)
            precondition(result.hasSuffix("\n" + draft) && result != draft)
        }
        let quick = QuickPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: QuickPanel.compactHeight),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        quick.isReleasedWhenClosed = false
        var expandedQuick = false
        let quickView = QuickChat(catalog: catalog, runtime: runtime, expand: { expandedQuick = true }, close: {}) { [weak quick] height in
            quick?.setContentSize(NSSize(width: 580, height: height))
        }
        quick.contentViewController = NSHostingController(rootView: quickView)
        quick.orderFront(nil)
        check()
        precondition(quick.canBecomeKey && !quick.canBecomeMain && quick.isVisible)
        runtime.draft = "One\nTwo\nThree\nFour"
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        precondition(quick.frame.height > QuickPanel.compactHeight && quick.frame.height < 210)
        runtime.draft = draft
        check()
        precondition(quick.frame.height == QuickPanel.compactHeight)
        quick.cancelOperation(nil)
        precondition(!quick.isVisible && quick.contentViewController == nil)
        check()
        print("Quick: open, dismiss and draft preservation passed")
        for page in [Page.preferences, .status, .insights, .models, .chat] {
            route.page = page
            check()
        }
        catalog.libraryOpen = true
        check()
        catalog.libraryOpen = false
        check()
        window.setContentSize(NSSize(width: 820, height: 540))
        window.appearance = NSAppearance(named: .darkAqua)
        frame = window.frame
        catalog.openWorkshop = true
        catalog.libraryOpen = true
        check()
        precondition(!catalog.openWorkshop)
        catalog.libraryOpen = false
        check()
        catalog.openSearch = true
        catalog.libraryOpen = true
        check()
        precondition(!catalog.openSearch)
        catalog.libraryOpen = false
        check()
        #if ZUN_WORKSPACE_TEST
        let previousSelection = catalog.selectionID
        catalog.optimized = true
        check()
        precondition(catalog.selectionID != previousSelection && runtime.canSubmit(catalog))
        catalog.libraryOpen = true
        check()
        catalog.libraryOpen = false
        route.page = .about
        check()
        route.page = .chat
        check()
        precondition(runtime.canSubmit(catalog))
        catalog.optimized = false
        check()
        catalog.useWorkspaceFixture(server: true, miraiFree: 24 * gib)
        let before = PreviewProbe.reads
        func checkPreview(_ phase: String, expected: Int, waitForRead: Bool = false, line: Int = #line) {
            step("memory preview: \(phase)", line: line)
            // SwiftUI schedules .task asynchronously. Wait for its first sample,
            // staying below the five-second refresh interval, then check for duplicates.
            if waitForRead {
                let deadline = ContinuousClock.now + .seconds(2)
                while PreviewProbe.reads - before < expected && ContinuousClock.now < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
            }
            check(line: line)
            let actual = PreviewProbe.reads - before
            precondition(actual == expected, "Memory preview \(phase): expected \(expected) reads, got \(actual)")
        }
        checkPreview("hidden", expected: 0)
        route.visible = true
        checkPreview("visible", expected: 1, waitForRead: true)
        route.visible = false
        checkPreview("hidden again", expected: 1)
        route.page = .about
        route.visible = true
        checkPreview("covered", expected: 1)
        route.page = .chat
        checkPreview("restored", expected: 2, waitForRead: true)
        route.visible = false
        catalog.useWorkspaceFixture()
        check()
        print("Memory previews: hidden, visible, covered and restored chat passed")
        if snapshots {
            let folder = URL(fileURLWithPath: "target/workspace-images", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for dark in [false, true] {
                if dark { quitDocument.checkpoint() }
                let alert = quitAlert()!
                precondition(alert.informativeText.contains("Canvas") == dark)
                precondition(!alert.informativeText.contains(draft) && alert.buttons[0].keyEquivalent == "\r")
                precondition(!alert.buttons[0].hasDestructiveAction && alert.buttons[1].hasDestructiveAction)
                alert.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                var response: NSApplication.ModalResponse?
                step("quit sheet")
                alert.beginSheetModal(for: window) { response = $0 }
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                precondition(window.attachedSheet === alert.window)
                let content = alert.window.contentView!
                let image = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
                content.cacheDisplay(in: content.bounds, to: image)
                try image.representation(using: .png, properties: [:])!.write(to:
                    folder.appendingPathComponent(dark ? "quit-canvas-dark.png" : "quit-draft-light.png"))
                alert.buttons[0].performClick(nil)
                check()
                precondition(response == .alertFirstButtonReturn && window.attachedSheet == nil)
                precondition(quitDocument.versions.count == (dark ? 1 : 0))
            }
            let sample = AnswerInfo(input: 128, output: 96, cached: 72, verificationPasses: 32,
                                    gpuPeak: 51.2, seconds: 3.8, first: 0.6, rate: 29.7, rateEstimated: true)
            catalog.optimized = true
            let compact = NSHostingController(rootView: quickView)
            compact.sizingOptions = []
            quick.contentViewController = compact
            quick.appearance = NSAppearance(named: .darkAqua)
            quick.setContentSize(NSSize(width: 580, height: QuickPanel.compactHeight))
            quick.orderFront(nil)
            check()
            let view = compact.view
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { throw CocoaError(.fileWriteUnknown) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: folder.appendingPathComponent("quick-dark.png"))
            runtime.draft = ""
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("quick-empty.png"))
            let quickSelection = UUID()
            let excerpt = "let answer = 42"
            runtime.draft = draft
            precondition(runtime.insertExcerpt(excerpt, canvas: quickSelection))
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            click(quick, at: NSPoint(x: 140, y: 29))
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(runtime.composerQuestion == QuickAction.shorten.prepare(draft))
            precondition(runtime.pendingExcerpt == excerpt && runtime.canvasID == quickSelection)
            precondition(runtime.draft == runtime.composerQuestion + "\n\n" + excerpt && !runtime.asking)
            let attached = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: attached)
            try attached.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("quick-canvas.png"))
            click(quick, at: NSPoint(x: 418, y: view.bounds.height - 24))
            precondition(expandedQuick && runtime.pendingExcerpt == excerpt && runtime.canvasID == quickSelection)
            runtime.removeExcerpt()
            runtime.draft = draft
            catalog.optimized = false
            let standard = NSHostingController(rootView: StudioPanel(runtime: runtime, catalog: catalog,
                web: WebChat(runtime: runtime, catalog: catalog)) { _ in })
            quick.contentViewController = standard
            quick.setContentSize(standard.view.fittingSize)
            check()
            standard.view.layoutSubtreeIfNeeded()
            let standardImage = standard.view.bitmapImageRepForCachingDisplay(in: standard.view.bounds)!
            standard.view.cacheDisplay(in: standard.view.bounds, to: standardImage)
            try standardImage.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("menu-native.png"))
            catalog.optimized = true
            let launcher = ModelLauncher(models: examples, available: 18 * gib, locked: false, close: {}, find: {}) {
                Button(Page.models.title) {}.buttonStyle(.link)
                Image(systemName: "ellipsis.circle")
            }.background(Color(nsColor: .windowBackgroundColor))
            let launcherHost = NSHostingController(rootView: launcher)
            quick.contentViewController = launcherHost
            quick.setContentSize(launcherHost.view.fittingSize)
            check()
            launcherHost.view.layoutSubtreeIfNeeded()
            let bounds = launcherHost.view.bounds
            guard let shot = launcherHost.view.bitmapImageRepForCachingDisplay(in: bounds) else { throw CocoaError(.fileWriteUnknown) }
            launcherHost.view.cacheDisplay(in: bounds, to: shot)
            guard let previewData = shot.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
            try previewData.write(to: folder.appendingPathComponent("launcher-dark.png"))
            let branchSession = Runtime()
            let prompt = Message(role: "user", content: "Как уменьшить расход памяти?")
            let answer = Message(role: "assistant", content: "Начните с контекста 4K. Оставьте дополнительный кеш выключенным.")
            let alternative = Message(role: "assistant", content: "Выберите модель меньшего размера.", family: answer.family)
            let nextQuestion = Message(role: "user", content: "А если нужен большой контекст?")
            branchSession.messages = [prompt, answer, nextQuestion, Message(role: "assistant", content: "Попробуйте 16K и проверьте запас памяти.")]
            branchSession.history = [
                ChatRecord(messages: [prompt, answer, Message(role: "user", content: "Как включить автокеш?"),
                                      Message(role: "assistant", content: "Откройте настройки запуска модели.")]),
                ChatRecord(messages: [prompt, alternative])
            ]
            let branchesHost = NSHostingController(rootView: BranchNavigator(answerID: answer.id, runtime: branchSession,
                choose: { _ in }, close: {}).background(Color(nsColor: .windowBackgroundColor)))
            quick.contentViewController = branchesHost
            quick.setContentSize(NSSize(width: 374, height: 378))
            check()
            branchesHost.view.layoutSubtreeIfNeeded()
            let branchBounds = branchesHost.view.bounds
            let branchesShot = branchesHost.view.bitmapImageRepForCachingDisplay(in: branchBounds)!
            branchesHost.view.cacheDisplay(in: branchBounds, to: branchesShot)
            try branchesShot.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("branches-dark.png"))
            let low = try snapshot(#""ready":false,"window":131072,"guard":"Qwen4: доступно 16,20 из 22 ГиБ.","launch_memory":{"available":17394617549,"required":23622320128}"#)
            let ready = try snapshot(#""ready":true,"window":131072,"speed":30.5,"gpu":42"#)
            let loadedMetal = try snapshot("\"ready\":true,\"model\":\"\(metalID)\",\"speed\":105.3,\"gpu\":52")
            let menuStates: [(String, WorkspaceMenu.Snapshot?)] = [
                ("menu-offline", nil), ("menu-idle", idle), ("menu-compact", low),
                ("menu-ready", ready), ("menu-omlx", mlxState), ("menu-metal", loadedMetal)
            ]
            for (name, state) in menuStates {
                var opened = false
                let menuHost = NSHostingController(rootView: WorkspaceMenu(chat: .shared, fixture: state, offlineFixture: state == nil) { action in
                    if case .workspace = action { opened = true }
                }
                    .background(Color(nsColor: .windowBackgroundColor)))
                quick.contentViewController = menuHost
                quick.setContentSize(menuHost.view.fittingSize)
                check()
                quick.setContentSize(menuHost.view.fittingSize)
                menuHost.view.layoutSubtreeIfNeeded()
                let bounds = menuHost.view.bounds
                precondition(bounds.width == 304 && bounds.height < 270 && bounds.height > 150, "\(name): \(bounds)")
                let bitmap = menuHost.view.bitmapImageRepForCachingDisplay(in: bounds)!
                menuHost.view.cacheDisplay(in: bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name + ".png"))
                click(quick, at: NSPoint(x: 90, y: 31))
                precondition(opened && runtime.draft == draft && !runtime.asking, name)
            }
            quick.orderOut(nil)
            catalog.optimized = false
            for dark in [false, true] {
                let preview = AnswerMetrics(info: sample).padding()
                    .background(dark ? Color.black : Color.white)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let renderer = ImageRenderer(content: preview)
                renderer.scale = 2
                guard let image = renderer.cgImage else { throw CocoaError(.fileWriteUnknown) }
                let bitmap = NSBitmapImageRep(cgImage: image)
                let data = bitmap.representation(using: .png, properties: [:])!
                try data.write(to: folder.appendingPathComponent(dark ? "stats-dark.png" : "stats-light.png"))
                let totals = Totals(requests: 18, generated: 12845)
                let strip = VStack(spacing: 12) {
                    SessionStrip(totals: totals, peak: 51.2)
                    SessionStrip(totals: totals, peak: nil)
                }.frame(width: 278).padding().background(dark ? Color.black : Color.white)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let menu = ImageRenderer(content: strip)
                menu.scale = 2
                guard let image = menu.cgImage,
                      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                try png.write(to: folder.appendingPathComponent(dark ? "menu-dark.png" : "menu-light.png"))
            }
            func capture(_ name: String, expectedRoot: URL? = nil, expectedProgress: Double? = nil,
                         streamingFixture: Bool = false, line: Int = #line) throws {
                step("snapshot \(name)", line: line)
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                precondition(runtime.child == nil && runtime.asking == streamingFixture && !runtime.storesHistory && catalog.root == expectedRoot)
                precondition(catalog.progress == expectedProgress && !catalog.busy)
                let view = host.view
                precondition(view.window === window && view.bounds.width >= 820)
                view.layoutSubtreeIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = bitmap.representation(using: .png, properties: [:])!
                try data.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
            }
            runtime.draft = ""
            catalog.optimized = true
            try capture("metal-start")
            catalog.libraryOpen = true
            try capture("metal-library")
            catalog.libraryOpen = false
            runtime.draft = "Сравни эти варианты.\nСоставь короткую таблицу."
            try capture("metal-expanded")
            precondition(runtime.insertExcerpt("Киото · Философская тропа\nПешком около двух часов."))
            try capture("composer-compact")
            runtime.removeExcerpt()
            precondition(runtime.draft == "Сравни эти варианты.\nСоставь короткую таблицу.")
            runtime.draft = ""
            runtime.messages = [Message(role: "user", content: "Что такое контекст?"),
                                Message(role: "assistant", content: "Контекст — это текст, который модель видит при подготовке ответа. В него входят ваш вопрос и предыдущие сообщения.",
                                        info: AnswerInfo(input: 45, output: 37, seconds: 1.2, first: 0.1, rate: 32.7))]
            try capture("metal-chat")
            let previousHistory = runtime.history
            runtime.history = ["План на неделю", "Сравнение моделей для программирования на Mac",
                               "Заметки к проекту", "Разбор отчёта"].map {
                ChatRecord(messages: [Message(role: "user", content: $0)])
            }
            runtime.history[1].togglePin()
            try capture("chat-history-dark")
            runtime.history = previousHistory
            runtime.messages = [Message(role: "user", content: "Как отсортировать список?"),
                                Message(role: "assistant", content: """
                                ## Сортировка в Python
                                Чтобы сохранить **исходный список**, используйте `sorted`.
                                | Метод | Результат |
                                | --- | --- |
                                | sorted | Новый список |
                                | sort | Меняет исходный |
                                ```python
                                print(sorted([3, 1, 2]))
                                ```
                                """)]
            try capture("metal-format")
            runtime.messages = []
            catalog.optimized = false
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: empty) }
            catalog.useEmptyLibrary(empty, available: 18 * gib)
            precondition(catalog.workspaceEstimate?.options.first?.fits == true)
            try capture("first-launch-dark", expectedRoot: empty)
            catalog.useWorkspaceFixture(server: true, miraiFree: 17 * gib, fixtureRoot: empty)
            try capture("qwen4-memory-dark", expectedRoot: empty)
            catalog.useWorkspaceFixture()
            try capture("compact-dark")
            let visible = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
            route.page = .preferences
            try capture("settings-compact-dark")
            let settingsDraft = runtime.draft
            click(window, at: NSPoint(x: 86, y: host.view.bounds.height - 210))
            try capture("privacy-compact-dark")
            precondition(route.page == .privacy && runtime.draft == settingsDraft && !runtime.storesHistory)
            // Press the third settings row in the fixed 820 × 540 fixture.
            let point = NSPoint(x: 86, y: host.view.bounds.height - 246)
            click(window, at: point)
            try capture("settings-models-dark")
            precondition(!catalog.libraryOpen && route.page == .models && window.attachedSheet == nil)
            precondition(visible == Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber)))
            route.page = .chat
            let projectRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: projectRoot) }
            route.projectFile = projectRoot.appendingPathComponent("library.json")
            let project = LocalProject(title: "Заметки о Mac", instructions: "Сравни варианты в таблице. Отделяй расчёты от измерений.",
                                       notes: [.init(name: "Контекст.md", content: "Сравнить память при 4K и 16K."),
                                               .init(name: "Сценарии.md", content: "Чат, программирование и длинные документы."),
                                               .init(name: "Методика.txt", content: "Сопоставить результаты с исходной таблицей.")])
            try LocalProject.save([project, LocalProject(title: "Разработка")], to: route.projectFile)
            var linked = ChatRecord(messages: [Message(role: "user", content: "Как выбрать размер контекста?")])
            linked.projectID = project.id
            let savedHistory = runtime.history
            runtime.history = [linked]
            route.projectsOpen = true
            try capture("projects-dark")
            let beforeLink = runtime.messages
            runtime.messages = [Message(role: "user", content: "Сколько памяти нужно для модели?"),
                                Message(role: "assistant", content: "Уточните размер модели и контекст.")]
            precondition(route.selectedProject == project.id)
            precondition(runtime.linkActiveChat(first: runtime.messages[0].id, from: nil, to: project.id))
            try capture("project-current-dark")
            window.setContentSize(NSSize(width: 1160, height: 760))
            runtime.draft = "Сохрани мой вопрос"
            try capture("project-wide-dark")
            window.appearance = NSAppearance(named: .aqua)
            try capture("project-wide-light")
            clickChat(975, 266)
            precondition(!route.projectsOpen && route.editorOpen && route.document.projectCopy)
            precondition(route.document.name == project.notes[0].name && route.document.content == project.notes[0].content)
            precondition(!route.document.changed && runtime.draft == "Сохрани мой вопрос")
            try capture("project-copy-light")
            route.document.checkpoint()
            route.document.append("Canvas only")
            let currentRevision = route.document.revision
            let cancel = Timer(timeInterval: 0.2, repeats: false) { _ in
                MainActor.assumeIsolated {
                    // Finish the alert through AppKit so the parent can receive the next click.
                    guard let button = NSApp.modalWindow?.defaultButtonCell?.controlView as? NSButton,
                          button.title == text("Cancel", "Отмена") else { fatalError("Missing Canvas cancel button") }
                    button.performClick(nil)
                }
            }
            RunLoop.main.add(cancel, forMode: .modalPanel)
            precondition(!route.document.openCopy(project.notes[1]))
            precondition(route.document.revision == currentRevision && route.document.content.hasSuffix("Canvas only"))
            precondition(route.document.versions.first?.body == project.notes[0].content)
            let unchanged = try LocalProject.read(route.projectFile)
            precondition(unchanged.first?.notes.first?.content == project.notes[0].content)
            try route.document.load(nil)
            route.editorOpen = false
            route.projectsOpen = true
            func projectSearch(in view: NSView) -> NSTextField? {
                guard !view.isHidden, view.alphaValue > 0 else { return nil }
                if let field = view as? NSTextField, field.isEnabled, field.isEditable,
                   field.placeholderString == text("Search documents and chats", "Поиск по документам и чатам"),
                   !field.visibleRect.isEmpty { return field }
                for child in view.subviews {
                    if let field = projectSearch(in: child) { return field }
                }
                return nil
            }
            let searchDeadline = ContinuousClock.now + .seconds(3)
            var searchTarget: NSTextField?
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.view.layoutSubtreeIfNeeded()
                if window.attachedSheet == nil { searchTarget = projectSearch(in: host.view) }
            } while searchTarget == nil && ContinuousClock.now < searchDeadline
            guard let search = searchTarget else { fatalError("Project search field unavailable after Canvas") }
            clickChat(440, 96)
            let focusDeadline = ContinuousClock.now + .seconds(2)
            while search.currentEditor() == nil && ContinuousClock.now < focusDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            guard let searchField = search.currentEditor() as? NSTextView, searchField.isFieldEditor,
                  window.firstResponder === searchField else {
                fatalError("Project search did not receive focus; key=\(window.isKeyWindow), sheet=\(window.attachedSheet != nil)")
            }
            searchField.insertText("контекст", replacementRange: searchField.selectedRange())
            precondition(searchField.string == "контекст")
            try capture("project-search-light")
            // The window can resize after Canvas closes. ProjectLibrary centers
            // its 780 pt column beside a 218 pt sidebar with 25 pt margins.
            let width = host.view.bounds.width
            let columnRight = width - 25 - max(0, width - 218 - 50 - 780) / 2
            clickChat(columnRight - 50, 182)
            precondition(!route.projectsOpen && runtime.composerQuestion == "Сохрани мой вопрос")
            precondition(runtime.pendingExcerpt == project.notes[0].content && !runtime.asking)
            try capture("project-draft-light")
            runtime.removeExcerpt()
            window.appearance = NSAppearance(named: .darkAqua)
            window.setFrame(frame, display: true)
            precondition(runtime.linkActiveChat(first: runtime.messages[0].id, from: project.id, to: nil))
            runtime.messages = beforeLink
            route.projectsOpen = false
            precondition(runtime.draft == "Сохрани мой вопрос")
            runtime.draft = ""
            runtime.history = savedHistory
            precondition(runtime.draft.isEmpty && route.document.content.isEmpty)
            route.document.append("Заметка для ZUN")
            route.editorOpen = true
            try capture("editor-compact-dark")
            route.document.append("# Заметки\n- **Проверить** данные\n\n```python\ndef total(items):\n    return sum(items) # сумма\n```")
            let originalText = route.document.content
            route.document.preview = true
            try capture("editor-preview-dark")
            runtime.draft = "Проверь пример"
            window.setContentSize(NSSize(width: 1160, height: 760))
            try capture("canvas-preview-dark")
            window.appearance = NSAppearance(named: .aqua)
            route.document.preview = false
            try capture("canvas-edit-light")
            let beforeMenu = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
            clickChat(1062, 38)
            guard let projectMenu = NSApp.windows.first(where: { $0.isVisible && $0.parent === window && !beforeMenu.contains($0.windowNumber) }),
                  let menuView = projectMenu.contentView, let image = menuView.bitmapImageRepForCachingDisplay(in: menuView.bounds) else {
                fatalError("Missing Canvas project menu")
            }
            menuView.cacheDisplay(in: menuView.bounds, to: image)
            try image.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("canvas-project.png"))
            // AppKit control sizes and popover margins vary between macOS releases.
            func canvasTarget(_ target: CanvasProbe.Target, in node: NSView) -> NSView? {
                if let marker = node as? CanvasProbe.Marker, marker.target == target { return marker }
                for child in node.subviews {
                    if let button = canvasTarget(target, in: child) { return button }
                }
                return nil
            }
            func clickCanvas(_ target: CanvasProbe.Target, in recipient: NSWindow,
                             expecting expected: CanvasProbe.Target? = nil, line: Int = #line) {
                // A long table can occupy the entire snapshot interval. Let AppKit
                // commit its scroll views before measuring or dispatching a click.
                if target == .nextPage || target == .previousPage || target == .firstPage || target == .lastPage {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                    recipient.contentView?.layoutSubtreeIfNeeded()
                    recipient.displayIfNeeded()
                }
                guard let root = recipient.contentView, let button = canvasTarget(target, in: root) else {
                    fatalError("Missing Canvas control at line \(line)")
                }
                let hit = button.convert(button.bounds, to: nil)
                precondition(!hit.isEmpty, "Hidden Canvas control at line \(line)")
                // Exercise the padding outside the narrow chevron glyphs.
                let x = target == .nextPage || target == .previousPage ? hit.minX + 4 : hit.midX
                step("Canvas click \(x), \(hit.midY)", line: line)
                click(recipient, at: NSPoint(x: x, y: hit.midY))
                if let expected {
                    // Allow SwiftUI to commit the new state before changing appearance or capturing it.
                    let deadline = ContinuousClock.now + .seconds(3)
                    while canvasTarget(expected, in: root) == nil {
                        precondition(ContinuousClock.now < deadline, "Canvas did not reach \(expected) at line \(line)")
                        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    }
                } else {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
                }
            }
            clickCanvas(.project(project.id), in: projectMenu)
            let copiedProject = try LocalProject.read(route.projectFile)[0]
            precondition(copiedProject.notes.count == project.notes.count + 1)
            precondition(copiedProject.notes[0].content.utf8.elementsEqual(originalText.utf8))
            route.document.content = originalText.replacingOccurrences(of: "Проверить", with: "Собрать")
                .replacingOccurrences(of: "sum(items)", with: "len(items)")
            route.document.checkpoint()
            route.document.content = originalText
            try capture("canvas-before-compare")
            clickCanvas(.compare, in: window)
            try capture("canvas-compare-light")
            window.appearance = NSAppearance(named: .darkAqua)
            try capture("canvas-compare-dark")
            precondition(route.document.versions.count == 1 && route.document.content == originalText)
            let previousText = route.document.versions[0].body
            clickCanvas(.filter(false), in: window)
            try capture("canvas-changes-only")
            precondition(canvasTarget(.filter(true), in: host.view) != nil)
            clickCanvas(.restore, in: window)
            precondition(route.document.content == previousText && route.document.versions.count == 2)
            precondition(route.document.versions[0].body == originalText)
            route.document.restore(route.document.versions[0])
            precondition(runtime.draft == "Проверь пример" && !runtime.asking)
            try capture("canvas-restored")
            func findCanvas(_ view: NSView) -> NSTextView? {
                if let editor = view as? NSTextView, editor.string == originalText { return editor }
                for child in view.subviews {
                    if let editor = findCanvas(child) { return editor }
                }
                return nil
            }
            guard let canvasEditor = findCanvas(host.view), window.makeFirstResponder(canvasEditor) else {
                fatalError("Missing Canvas text editor: \(String(describing: window.firstResponder.map { type(of: $0) }))")
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            canvasEditor.setSelectedRange((originalText as NSString).range(of: "return sum(items) # сумма"))
            try capture("canvas-selection")
            clickCanvas(.attach, in: window)
            precondition(runtime.pendingExcerpt == "return sum(items) # сумма" && runtime.canvasID != nil)
            let beforeEdit = runtime.messages
            runtime.messages += [Message(role: "user", content: runtime.draft, canvasID: runtime.canvasID),
                                 Message(role: "assistant", content: "return sum(items, start=0)")]
            runtime.draft = ""
            try capture("canvas-reply")
            clickCanvas(.review, in: window)
            try capture("canvas-review-dark")
            window.appearance = NSAppearance(named: .aqua)
            try capture("canvas-review-light")
            precondition(route.document.content == originalText)
            clickCanvas(.dismiss, in: window)
            precondition(route.document.proposal(in: runtime.messages) == nil && route.document.content == originalText)
            let selectedCode = (originalText as NSString).range(of: "return sum(items) # сумма")
            precondition(route.document.attach(selectedCode, to: runtime))
            runtime.messages[runtime.messages.count - 2].canvasID = runtime.canvasID
            runtime.draft = ""
            try capture("canvas-retry")
            clickCanvas(.review, in: window)
            clickCanvas(.accept, in: window)
            precondition(route.document.content == originalText.replacingOccurrences(of: "return sum(items) # сумма", with: "return sum(items, start=0)"))
            precondition(route.document.versions[0].body == originalText)
            route.document.restore(route.document.versions[0])
            runtime.messages = beforeEdit
            runtime.draft = ""
            window.appearance = NSAppearance(named: .darkAqua)
            window.setFrame(frame, display: true)
            precondition(route.document.content == originalText && route.document.changed)
            route.document.append(String(repeating: "\n", count: 256))
            precondition(route.document.supportsPreview)
            let notation = #"""
            ## Расчёт скорости
            Средняя скорость на участке:
            $$
            v = \frac{s_2 - s_1}{t_2 - t_1}
            $$
            Длина участка на плоскости:
            $$s = \sqrt{x^2 + y^2}$$
            ```mermaid
            flowchart LR
            A[Координаты] --> B[Длина] --> C[Скорость]
            ```
            """#
            window.setContentSize(NSSize(width: 1160, height: 760))
            route.document.content = notation
            route.document.preview = true
            try capture("notation-canvas-dark")
            window.appearance = NSAppearance(named: .aqua)
            try capture("notation-canvas-light")
            clickCanvas(.notation(raw: false), in: window, expecting: .notation(raw: true))
            try capture("notation-source-light")
            clickCanvas(.notation(raw: true), in: window)
            precondition(canvasTarget(.notation(raw: true), in: host.view) == nil)
            precondition(route.document.content == notation && route.document.preview)
            let itinerary = "## Киото · маршрут\nДень | Район | Пешком\n:--- | :---: | ---:\n" +
                (1...300).map { "\($0) | \($0.isMultiple(of: 2) ? "Арасияма" : "Хигасияма") | \($0 + 1) км" }.joined(separator: "\n")
            route.document.content = itinerary
            func turnPage(_ target: CanvasProbe.Target, to number: Int, line: Int = #line) {
                clickCanvas(target, in: window, expecting: .page(number, of: 3), line: line)
                precondition(route.document.content == itinerary && route.document.preview)
            }
            try capture("canvas-pages-light")
            precondition(canvasTarget(.page(1, of: 3), in: host.view) != nil)
            turnPage(.nextPage, to: 2)
            window.appearance = NSAppearance(named: .darkAqua)
            try capture("canvas-pages-dark")
            precondition(canvasTarget(.page(2, of: 3), in: host.view) != nil)
            turnPage(.lastPage, to: 3)
            try capture("canvas-pages-last")
            turnPage(.previousPage, to: 2)
            turnPage(.firstPage, to: 1)
            try capture("canvas-pages-first")
            window.appearance = NSAppearance(named: .darkAqua)
            window.setFrame(frame, display: true)
            route.editorOpen = false
            let beforeNotation = runtime.messages
            runtime.messages = [Message(role: "user", content: "Как рассчитать скорость?"),
                                Message(role: "assistant", content: notation.replacingOccurrences(
                                    of: "Средняя скорость на участке:", with: "Скорость $v$ на участке от $s_1$ до $s_2$:"))]
            try capture("notation-chat-dark")
            runtime.messages = beforeNotation
            precondition(route.document.changed && runtime.draft.isEmpty)
            try route.document.load(nil)
            catalog.useWorkspaceFixture(server: true)
            runtime.effort = "high"
            try capture("reasoning-dark")
            catalog.useWorkspaceFixture()
            catalog.openWorkshop = true
            catalog.libraryOpen = true
            try capture("workshop-dark")
            catalog.libraryOpen = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            catalog.openSearch = true
            catalog.libraryOpen = true
            try capture("download-folder-dark")
            catalog.useWorkspaceFixture(fixtureRoot: empty)
            route.visible = true
            let readsBeforeCatalog = PreviewProbe.reads
            try capture("download-dark", expectedRoot: empty)
            precondition(PreviewProbe.reads > readsBeforeCatalog)
            precondition(!catalog.openSearch && catalog.progress == nil)
            catalog.previewTransfer(0.42)
            try capture("download-progress-dark", expectedRoot: empty, expectedProgress: 0.42)
            catalog.previewTransfer(1)
            try capture("download-check-dark", expectedRoot: empty, expectedProgress: 1)
            catalog.previewTransfer(nil)
            route.visible = false
            catalog.useWorkspaceFixture()
            precondition(catalog.progress == nil && catalog.transferDetail.isEmpty)
            catalog.libraryOpen = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(window.frame == frame && runtime.draft.isEmpty)
            window.setContentSize(NSSize(width: 1160, height: 760))
            catalog.optimized = true
            try capture("zun-desktop-dark")
            let beforeSession = runtime.messages
            func clickChat(_ x: CGFloat, _ y: CGFloat, target: NSWindow? = nil, line: Int = #line) {
                step("click", line: line)
                let recipient = target ?? window
                let point = NSPoint(x: x, y: (target?.contentView?.bounds.height ?? host.view.bounds.height) - y)
                click(recipient, at: point)
                RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            }
            let question = "Как собрать маршрут по дням на Swift?"
            let prefix = """
            ## Маршрут по дням
            Сначала сгруппируем **остановки**, затем отсортируем номера дней.

            День | Район | Пешком
            --- | --- | ---
            1 | Восток | 4 км
            2 | Запад | 5 км

            ```swift
            let days = Dictionary(grouping: stops, by: \\.day)
            let numbers = days.keys.sorted()
            """
            runtime.messages = []
            runtime.draft = question
            runtime.liveReply.reset()
            runtime.asking = true
            let reasoning = "План маршрута: сгруппировать остановки по дням и сохранить их исходный порядок внутри каждой группы."
            runtime.liveReply.reasoning = reasoning
            try capture("thinking", streamingFixture: true)
            clickChat(320, 160)
            try capture("thinking-expanded", streamingFixture: true)
            runtime.liveReply.append(prefix)
            try capture("stream-code", streamingFixture: true)
            runtime.liveReply.append("\n```")
            try capture("stream-closed", streamingFixture: true)
            runtime.asking = false
            runtime.draft = ""
            runtime.messages = [Message(role: "user", content: question),
                                Message(role: "assistant", content: prefix + "\n```", reasoning: reasoning,
                                        id: runtime.liveReply.messageID)]
            runtime.liveReply.reset()
            try capture("stream-final")
            window.appearance = NSAppearance(named: .aqua)
            try capture("stream-light")
            clickChat(320, 160)
            try capture("reasoning-toggle-light")
            window.appearance = NSAppearance(named: .darkAqua)
            runtime.messages = [
                Message(role: "user", content: "Как провести утро в Киото без спешки?"),
                Message(role: "assistant", content: """
                Начните с **Философской тропы**. Утром вдоль канала тихо, а весь маршрут можно пройти пешком.

                ## Прогулка на два часа
                **07:00 · Серебряный павильон**
                Спуститесь к каналу и идите на юг вдоль воды.

                **07:40 · Хонэн-ин**
                Сверните к воротам под соломенной крышей.

                **08:30 · Нандзэн-дзи**
                Закончите прогулку у кирпичного акведука.
                """, info: sample)
            ]
            try capture("session-dark")
            let previousChats = runtime.history
            runtime.history = ["Путеводитель по Киото", "Маршрут на Swift", "План на три дня",
                               "Сады Арасиямы", "Заметки к поездке", "Список книг"].enumerated().map { index, title in
                var chat = ChatRecord(messages: [Message(role: "user", content: title)])
                if index == 0 { chat.togglePin() }
                if index < 5 { chat.lastReplyAt = Calendar.current.date(byAdding: .day, value: [0, 0, -1, -3, -9][index], to: .now) }
                return chat
            }
            try capture("history-periods-dark")
            window.appearance = NSAppearance(named: .aqua)
            try capture("history-periods-light")
            window.appearance = NSAppearance(named: .darkAqua)
            runtime.history = previousChats
            runtime.draft = "Сверь маршрут с заметками."
            precondition(runtime.insertExcerpt("Киото · Философская тропа\nПешком около двух часов."))
            runtime.photo = try ChatPhoto(url: Bundle.main.url(forResource: "Fox", withExtension: "png")!,
                                          selection: catalog.selectionID)
            try capture("composer-dark")
            func preview(_ open: CanvasProbe.Target, close: CanvasProbe.Target, name: String) throws {
                let draft = runtime.draft
                let jpeg = runtime.photo?.jpeg
                func presented() -> NSWindow? {
                    NSApp.windows.first {
                        guard $0.isVisible, let root = $0.contentView else { return false }
                        return canvasTarget(close, in: root) != nil
                    }
                }
                precondition(presented() == nil)
                clickCanvas(open, in: window)
                let deadline = ContinuousClock.now + .seconds(3)
                while presented() == nil && ContinuousClock.now < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                guard let popover = presented(), let content = popover.contentView else {
                    fatalError("Missing \(name) after attachment click")
                }
                guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
                    fatalError("Cannot capture \(name) at \(content.bounds)")
                }
                content.cacheDisplay(in: content.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name + ".png"))
                clickCanvas(close, in: popover)
                let dismissal = ContinuousClock.now + .seconds(3)
                while presented() != nil {
                    precondition(ContinuousClock.now < dismissal, "\(name) did not close")
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                precondition(runtime.draft.utf8.elementsEqual(draft.utf8) && runtime.photo?.jpeg == jpeg)
                precondition(runtime.composerQuestion == "Сверь маршрут с заметками." && runtime.photo != nil && runtime.pendingExcerpt != nil)
            }
            try preview(.photoPreview, close: .closePhoto, name: "photo-preview")
            window.appearance = NSAppearance(named: .aqua)
            try capture("composer-light")
            try preview(.excerptPreview, close: .closeExcerpt, name: "excerpt-preview")
            runtime.photo = nil
            runtime.removeExcerpt()
            precondition(runtime.draft == "Сверь маршрут с заметками.")
            runtime.draft = ""
            try capture("session-light")
            catalog.optimized = true
            route.engineFixture = mlxState
            runtime.draft = "Сравни профили"
            clickChat(1010, 70)
            try capture("engine-omlx-light")
            window.appearance = NSAppearance(named: .darkAqua)
            route.engineFixture = onMetal
            try capture("engine-metal-dark")
            precondition(runtime.draft == "Сравни профили" && runtime.child == nil)
            clickChat(929, 70)
            route.engineFixture = nil
            catalog.optimized = false
            runtime.draft = ""
            window.appearance = NSAppearance(named: .aqua)
            runtime.messages = beforeSession
            try capture("zun-desktop-light")
            catalog.optimized = false
            catalog.useEmptyLibrary(empty, available: 4 * gib)
            precondition(catalog.workspaceEstimate?.options.contains(where: \.fits) == false)
            try capture("low-memory-light", expectedRoot: empty)
            catalog.useWorkspaceFixture(server: true, miraiFree: 24 * gib)
            try capture("qwen4-memory-light")
            PreviewProbe.available = 24 * gib
            route.visible = true
            catalog.libraryOpen = true
            try capture("qwen4-library-light")
            catalog.libraryOpen = false
            route.visible = false
            PreviewProbe.available = nil
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            let contents = try FileManager.default.contentsOfDirectory(atPath: empty.path)
            precondition(contents.isEmpty)
            catalog.useWorkspaceFixture()
            catalog.libraryOpen = true
            try capture("library-light")
            PreviewProbe.available = 16 * gib
            route.visible = true
            runtime.draft = "Сравни две модели"
            catalog.previewFiles([
                GGUFModel(file: empty.appendingPathComponent("Qwen3-8B-Q4_K_M.gguf"), size: 5_030_000_000,
                          museGlimmer: false, layout: .init(maximum: 32768, bytesPerToken: 147456, q8Compatible: true)),
                GGUFModel(file: empty.appendingPathComponent("Qwen3-32B-Q4_K_M.gguf"), size: 19_760_000_000,
                          museGlimmer: false, layout: .init(maximum: 32768, bytesPerToken: 262144, q8Compatible: true))
            ])
            catalog.selectGGUF(catalog.ggufs[0], remember: false)
            try capture("model-import-light")
            window.appearance = NSAppearance(named: .darkAqua)
            try capture("model-import-dark")
            clickChat(1034, 213)
            guard let launchPanel = window.attachedSheet, let panelView = launchPanel.contentView,
                  let panelImage = panelView.bitmapImageRepForCachingDisplay(in: panelView.bounds) else {
                fatalError("Selected GGUF settings did not open")
            }
            panelView.cacheDisplay(in: panelView.bounds, to: panelImage)
            try panelImage.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("library-launch.png"))
            clickChat(382, panelView.bounds.height - 37, target: launchPanel)
            precondition(window.attachedSheet == nil)
            clickChat(550, 86)
            guard let filter = window.firstResponder as? NSTextView, filter.isFieldEditor else {
                fatalError("Local model filter did not receive focus")
            }
            filter.insertText("GGUF 32B", replacementRange: filter.selectedRange())
            try capture("library-filter")
            filter.insertText(" XYZ", replacementRange: filter.selectedRange())
            try capture("library-no-match")
            filter.insertText("", replacementRange: NSRange(location: 0, length: filter.string.utf16.count))
            window.setContentSize(NSSize(width: 820, height: 540))
            try capture("model-compact-dark")
            window.setContentSize(NSSize(width: 1160, height: 760))
            precondition(runtime.draft == "Сравни две модели" && catalog.gguf?.id == catalog.ggufs[0].id)
            runtime.draft = ""
            route.visible = false
            PreviewProbe.available = nil
            window.appearance = NSAppearance(named: .aqua)
            catalog.previewFiles([])
            catalog.useWorkspaceFixture()
            catalog.libraryOpen = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            catalog.openSearch = true
            catalog.libraryOpen = true
            try capture("download-light")
            catalog.openLocalModels = true
            try capture("local-return-light")
            precondition(!catalog.openLocalModels && runtime.draft.isEmpty)
            catalog.libraryOpen = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            route.page = .about
            try capture("updates-light")
            route.page = .chat
            try capture("chat-light")
            runtime.messages = [
                Message(role: "user", content: "Как вывести приветствие на Swift?"),
                Message(role: "assistant", content: "Используйте функцию `print`:\n```swift\nprint(\"Привет, ZUN!\")\n```")
            ]
            window.appearance = NSAppearance(named: .darkAqua)
            try capture("conversation-dark")
            precondition(!catalog.optimized)
            let originalMessages = runtime.messages
            runtime.messages = (0..<45).flatMap { i in
                [Message(role: "user", content: "Demo"),
                 Message(role: "assistant", content: "Demo", info: AnswerInfo(rate: 24 + 7 * sin(Double(i)), rateEstimated: i % 7 == 2))]
            }
            route.monitorFixture = (0..<45).map { i in
                let x = Double(i)
                let cpu = 22 + 15 * cos(x * 0.6)
                let gpu = 45 + 32 * sin(x * 0.3)
                let available = Int64((20 + 2 * cos(x * 0.2)) * Double(gib))
                return MonitorPoint(cpu: cpu, gpu: gpu, available: available, temperature: 48 + 8 * sin(x * 0.2))
            }
            route.page = .system
            route.visible = true
            try capture("monitor-dark")
            window.appearance = NSAppearance(named: .aqua)
            try capture("monitor-light")
            window.setContentSize(NSSize(width: 820, height: 540))
            try capture("monitor-compact")
            clickChat(668, 396)
            try capture("monitor-measured")
            window.setContentSize(NSSize(width: 1160, height: 760))
            route.page = .preferences
            try capture("settings-light")
            precondition(route.page == .preferences)
            route.search = "история"
            try capture("privacy-result-light")
            clickChat(86, 174)
            try capture("privacy-search-light")
            precondition(route.page == .privacy && !runtime.storesHistory)
            route.page = .preferences
            route.search = "температура"
            try capture("settings-search-light")
            route.search = ""
            window.appearance = NSAppearance(named: .darkAqua)
            route.visible = false
            route.page = .chat
            route.monitorFixture = nil
            runtime.messages = originalMessages
            route.document.append(runtime.messages.last!.content)
            route.editorOpen = true
            try capture("editor-split-dark")
            precondition(runtime.draft.isEmpty && route.document.content == runtime.messages.last!.content)
            route.editorOpen = false
            try route.document.load(nil)
            let sources = [
                LookupSource(address: "https://docs.swift.org/swift-book/", title: "Язык Swift"),
                LookupSource(address: "https://developer.apple.com/documentation/swift/print(_:separator:terminator:)", title: "Функция print")
            ]
            var activity = TurnActivity(phase: .context, sources: sources)
            activity.cancel()
            precondition(activity.phase == .stopped && activity.sources.isEmpty)
            activity = TurnActivity(phase: .waiting, sources: sources)
            activity.cancel(failed: true)
            activity.cancel()
            precondition(activity.phase == .failed && activity.sources.isEmpty)
            var measuredReply = sample
            measuredReply.sources = sources
            runtime.messages[1].info = measuredReply
            runtime.draft = "Черновик"
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let activityPoint = NSPoint(x: host.view.bounds.width - 78, y: host.view.bounds.height - 37)
            func toggleFind() {
                let point = NSPoint(x: activityPoint.x - 38, y: activityPoint.y)
                click(window, at: point)
                RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            }
            toggleFind()
            if let field = window.firstResponder as? NSTextView, field.isFieldEditor {
                field.insertText("Swift", replacementRange: field.selectedRange())
            }
            try capture("find-in-chat-dark")
            toggleFind()
            precondition(runtime.draft == "Черновик")
            click(window, at: activityPoint)
            try capture("reply-activity-dark")
            precondition(runtime.draft == "Черновик" && runtime.messages[1].info?.sources?.count == 2)
            runtime.messages += [Message(role: "user", content: "А как вывести число?"),
                                 Message(role: "assistant", content: "`print(42)`", info: AnswerInfo(input: 14, output: 5))]
            try capture("reply-switcher-dark")
            runtime.asking = true
            runtime.cancelAnswer()
            precondition(runtime.turnActivity.phase == .stopped && runtime.draft == "Черновик")
            runtime.newChat()
            precondition(runtime.turnActivity.phase == .idle && runtime.history.first?.messages.count == 4)
            runtime.draft = ""
        }
        #endif
        window.orderOut(nil)
        print("Workspace: settings, monitoring, library, workshop and search preserved frame and draft")
    }
}

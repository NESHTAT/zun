import AppKit
import CryptoKit
import CoreText
import MachO

// The app build compiles the window and menu views separately.
@main
enum MLXBundleTests {
    static func checkHistoryRecovery(in root: URL, record: ChatRecord) throws {
        let fs = FileManager.default
        let file = root.appendingPathComponent("history.json")
        let initial = try ChatStorage.load(in: root)
        precondition(initial.isEmpty)
        try ChatStorage.save([record], in: root)
        let original = try Data(contentsOf: file)

        // A truncated archive is not the same as an empty first launch.
        let truncated = Data(original.dropLast())
        try ChatStorage.writePrivate(truncated, to: file)
        do {
            _ = try ChatStorage.load(in: root)
            fatalError("truncated history accepted")
        } catch is DecodingError {}
        let untouched = try Data(contentsOf: file)
        precondition(untouched == truncated)
        try ChatStorage.writePrivate(original, to: file)

        // Reject the whole import if a later record has an unsupported role.
        let invalid = ChatRecord(messages: [Message(role: "system", content: "fixture")])
        let mixed = try ChatStorage.export([record, invalid])
        precondition((try? ChatStorage.decode(mixed)) == nil)
        let large = ChatRecord(messages: [Message(role: "user", content: String(repeating: "x", count: ChatStorage.maximum))])
        do {
            try ChatStorage.save([large], in: root)
            fatalError("history limit ignored")
        } catch CocoaError.fileWriteOutOfSpace {}
        let retained = try Data(contentsOf: file)
        precondition(retained == original)

        // Fail the final rename after the temporary file was written.
        let backup = root.appendingPathComponent("backup.json")
        try fs.moveItem(at: file, to: backup)
        try fs.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try ChatStorage.save([], in: root)
            fatalError("replaced a directory")
        } catch CocoaError.fileWriteUnknown {}
        let entries = try fs.contentsOfDirectory(atPath: root.path)
        precondition(Set(entries) == ["backup.json", "history.json"])
        try fs.removeItem(at: file)
        try fs.moveItem(at: backup, to: file)
        try ChatStorage.save([record, record], in: root)
        let retried = try ChatStorage.load(in: root)
        precondition(retried.count == 2 && retried[0].messages.map(\.content) == record.messages.map(\.content))
        print("History: truncated file, invalid import, size limit, failed rename and retry passed")
    }

    @MainActor static func checkExperience() throws {
        precondition(Catalog.remainingTime(59) == text("59 s", "59 с"))
        precondition(Catalog.remainingTime(3600) == text("1 h", "1 ч"))
        precondition(Catalog.remainingTime(3610) == text("1 h 1 min", "1 ч 1 мин"))
        let unknown = SmartSelect.rank(ram: 8*gib, available: nil, disk: 40*gib, cores: 8)
        precondition(unknown.allSatisfy { !$0.fits && $0.headroom == nil })
        let fs = FileManager.default
        let folder = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fs.removeItem(at: folder) }
        let history = [Message(role: "system", content: "instruction"), Message(role: "user", content: "old"),
                       Message(role: "assistant", content: "reply"), Message(role: "user", content: "current")]
        let trimmed = try WorkspaceChat.contextSuffix(history, dropping: 2)
        precondition(trimmed.map(\.content) == ["instruction", "current"])
        let plain = try WorkspaceChat.contextSuffix(Array(history.dropFirst()), dropping: 2)
        precondition(plain.map(\.content) == ["current"])
        for invalid in [-2, 1, 4, Int.max] {
            precondition((try? WorkspaceChat.contextSuffix(history, dropping: invalid)) == nil)
        }
        let metrics = AnswerInfo(input: 42, output: 9, omittedPairs: 1, cached: 18, verificationPasses: 3,
                                 gpuPeak: 49.5, engineFirst: 0.30, engineVisible: 0.55)
        let suite = "zun-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let insights = LocalInsights(defaults: defaults)
        insights.record(metrics)
        precondition(insights.days.isEmpty && insights.current.replies == 1)
        insights.setEnabled(true)
        let today = Date()
        for offset in -8...0 {
            insights.record(metrics, at: Calendar.current.date(byAdding: .day, value: offset, to: today)!)
        }
        insights.record(AnswerInfo(input: 100, output: 20, first: 2), at: today)
        insights.record(AnswerInfo(input: 58, output: 12, cached: 0, first: 1), at: today)
        let counters = LocalInsights(defaults: defaults)
        precondition(counters.days.count == 7 && counters.current.replies == 0)
        let daily = counters.week(at: today).last!.counts
        precondition(daily.replies == 3 && daily.firstMean == 1.5 && daily.reuse == 0.18)
        counters.setEnabled(false)
        precondition(LocalInsights(defaults: defaults).days.isEmpty)
        var savedMetrics = metrics
        savedMetrics.first = 0.67
        var cpu = ServerGuard.TurnCPU()
        for value: Float? in [60, 75, 62, nil, .nan, .infinity, -1, 0, 125] { cpu.record(value) }
        savedMetrics.cpuPeak = cpu.peak.map(Double.init)
        savedMetrics.applyBalance(["cpu_peak_c": 62, "gpu_peak_c": 49, "cooling_s": 0.25, "pacing_s": 1.5])
        cpu.beginTurn()
        precondition(cpu.peak == nil)
        cpu.record(57)
        var nextTurn = AnswerInfo(cpuPeak: cpu.peak.map(Double.init))
        nextTurn.applyBalance(["cpu_peak_c": 64])
        precondition(nextTurn.cpuPeak == 64)
        precondition(savedMetrics.summary == metrics.summary)
        var invalid = AnswerInfo()
        invalid.applyBalance(["cpu_peak_c": 125, "gpu_peak_c": 0, "cooling_s": -1, "pacing_s": .infinity])
        precondition(invalid.balanceRows.isEmpty)
        let record = ChatRecord(messages: [Message(role: "user", content: "пример"),
                                            Message(role: "assistant", content: "ok", reasoning: "not stored", info: savedMetrics)])
        try checkHistoryRecovery(in: folder.appendingPathComponent("Recovery"), record: record)
        let projectFile = folder.appendingPathComponent("Projects/library.json")
        let searchable = [
            Message(role: "user", content: "Пример примера"),
            Message(role: "assistant", content: String(repeating: "🌿", count: 300) + "пример\nответа"),
            Message(role: "assistant", content: "Other", reasoning: "пример"),
            Message(role: "system", content: "пример")
        ]
        let hits = ChatFind.matches(searchable, query: " ПРИМЕР ")
        precondition(hits.map(\.id) == searchable.prefix(2).map(\.id))
        precondition(hits[1].preview.contains("пример ответа") && hits[1].preview.hasPrefix("…"))
        precondition(ChatFind.matches(searchable, query: " \n").isEmpty)
        let project = LocalProject(title: "Research", instructions: "Review", notes: [.init(name: "a.md", content: "private")])
        try LocalProject.save([project], to: projectFile)
        let loaded = try LocalProject.read(projectFile)
        precondition(loaded.first?.notes.first?.content == "private" && loaded.first?.id == project.id)
        do { try LocalProject.save([project, project], to: projectFile); fatalError("duplicate project") } catch {}
        let intact = try LocalProject.read(projectFile)
        precondition(intact.count == 1)
        try checkProjectReplies(file: projectFile, project: project, record: record)
        var linked = record
        linked.projectID = project.id
        let portable = try ChatStorage.export([linked])
        precondition(!String(decoding: portable, as: UTF8.self).contains("projectID"))
        let imported = try ChatStorage.decode(ChatStorage.encode([linked]))
        precondition(imported.first?.projectID == nil)
        try ChatStorage.save([linked], in: folder)
        try checkDocumentReview(in: folder)
        let restored = try ChatStorage.load(in: folder)
        precondition(restored.first?.projectID == project.id)
        let session = Runtime()
        session.history = restored
        session.resumeChat(restored[0])
        precondition(session.exportable.first?.projectID == project.id)
        session.unlinkProject(project.id)
        precondition(session.exportable.first?.projectID == nil && !session.messages.isEmpty)
        let first = session.messages[0].id
        session.draft = "Unsent"
        session.asking = true
        precondition(!session.linkActiveChat(first: first, from: nil, to: project.id))
        session.asking = false
        precondition(!session.linkActiveChat(first: UUID(), from: nil, to: project.id))
        precondition(session.linkActiveChat(first: first, from: nil, to: project.id))
        precondition(!session.linkActiveChat(first: first, from: nil, to: UUID()))
        precondition(session.draft == "Unsent" && session.messages.count == 2 && session.history.isEmpty)
        session.draft = ""
        session.newChat()
        precondition(session.activeProject == nil && session.history.first?.projectID == project.id)
        session.resumeChat(session.history[0])
        precondition(session.linkActiveChat(first: first, from: project.id, to: nil))
        precondition(session.activeProject == nil && session.activeTitle == "пример")
        precondition(restored.first?.messages.last?.content == "ok" && restored.first?.messages.last?.reasoning == "")
        let measured = restored.first?.messages.last?.info
        precondition(measured?.omittedPairs == 1 && measured?.contextNote != nil)
        precondition(measured?.cached == 18 && measured?.verificationPasses == 3 && measured?.gpuPeak == 49.5)
        precondition(measured?.first == 0.67 && measured?.engineFirst == 0.30 && measured?.engineVisible == 0.55)
        precondition(measured?.cpuPeak == 75 && measured?.coolingSeconds == 0.25 && measured?.pacingSeconds == 1.5)
        precondition(measured?.balanceRows.count == 4)
        precondition(measured?.description.contains(metrics.duration(0.25)) == true)
        let visible = text("First text from engine", "Первый текст от ядра")
        precondition(measured?.rows(includingSummary: false).first { $0.label == visible }?.value == metrics.duration(0.55))
        precondition(measured?.description.contains(visible) == true)
        precondition(AnswerInfo(engineFirst: 0, engineVisible: 0).engineTimings.count == 2)
        precondition(AnswerInfo(engineFirst: 0.5, engineVisible: 0.4).engineTimings.count == 1)
        precondition(AnswerInfo(engineVisible: 0.3).engineTimings.isEmpty)
        let request = String(decoding: try JSONEncoder().encode(record.messages), as: UTF8.self)
        precondition(!request.contains("engineVisible") && !request.contains("engineFirst"))
        precondition(!request.contains("cpuPeak") && !request.contains("coolingSeconds") && !request.contains("pacingSeconds"))
        precondition(!request.contains("omittedPairs"))
        precondition(!request.contains("verificationPasses") && !request.contains("gpuPeak") && !request.contains("cached"))
        let oldInfo = try JSONDecoder().decode(AnswerInfo.self, from: Data(#"{"input":5,"image":false}"#.utf8))
        precondition(oldInfo.cached == nil && oldInfo.verificationPasses == nil && oldInfo.gpuPeak == nil)
        precondition(oldInfo.rows.count == 1)
        var totals = Totals()
        totals.record(prompt: 900, generated: 2, cached: nil, seconds: 1)
        precondition(totals.reportedCache == nil && totals.cacheRate == nil)
        totals.record(prompt: 20, generated: 3, cached: 0, seconds: 2)
        precondition(totals.reportedCache == 0 && totals.cacheRate == 0)
        totals.record(prompt: 80, generated: 4, cached: 75, seconds: 3)
        totals.record(prompt: 10, generated: 1, cached: 11, seconds: 1)
        precondition(totals.cacheRate == 0.75 && totals.prompt == 1010 && totals.generated == 10)
        let legacyTotals = Data(#"{"requests":3,"prompt":1000,"cached":100,"generated":40,"seconds":5}"#.utf8)
        var lifetime = try JSONDecoder().decode(Totals.self, from: legacyTotals)
        precondition(lifetime.reportedCache == 100 && lifetime.cacheRate == nil)
        lifetime.record(prompt: 40, generated: 8, cached: 20, seconds: 2)
        let savedTotals = try JSONDecoder().decode(Totals.self, from: JSONEncoder().encode(lifetime))
        precondition(savedTotals.reportedCache == 120 && savedTotals.cacheRate == 0.5)
        precondition(savedTotals.requests == 4 && savedTotals.seconds == 7 && savedTotals.prompt == 1040)
        precondition(oldInfo.contextNote == nil && AnswerInfo(omittedPairs: 0).contextNote == nil)
        precondition(AnswerInfo(rate: 24, rateEstimated: true).summary.contains("≈"))
        precondition(!AnswerInfo(rate: 24, rateEstimated: false).summary.contains("≈"))
        let data = try Data(contentsOf: folder.appendingPathComponent("history.json"))
        precondition(!String(decoding: data, as: UTF8.self).contains("not stored"))
        let legacy = Data(#"[{"messages":[{"role":"user","content":"Original question"}]}]"#.utf8)
        var saved = try JSONDecoder().decode([ChatRecord].self, from: legacy)[0]
        precondition(!saved.isPinned && saved.title == "Original question")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let afterDST = calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 0, minute: 5))!
        precondition(ChatPeriod.group(saved, now: afterDST, calendar: calendar) == .undated)
        for (offset, expected) in [(0, ChatPeriod.today), (-1, .yesterday), (-2, .week), (-7, .week), (-8, .earlier)] {
            saved.lastReplyAt = calendar.date(byAdding: .day, value: offset, to: afterDST)
            precondition(ChatPeriod.group(saved, now: afterDST, calendar: calendar) == expected)
        }
        saved.togglePin()
        precondition(ChatPeriod.group(saved, now: afterDST, calendar: calendar) == .pinned)
        let exportedChat = try ChatStorage.export([saved])
        precondition(!String(decoding: exportedChat, as: UTF8.self).contains("lastReplyAt"))
        saved.rename("  План\n проекта  ")
        try ChatStorage.save([saved, record], in: folder)
        var reopened = try ChatStorage.load(in: folder)[0]
        precondition(reopened.lastReplyAt == saved.lastReplyAt)
        let resumed = Runtime()
        resumed.history = [reopened]
        resumed.resumeChat(reopened)
        resumed.updateActiveLabel(title: "Renamed")
        precondition(resumed.activeTitle == "Renamed" && resumed.activePinned)
        resumed.newChat()
        precondition(resumed.history.first?.lastReplyAt == saved.lastReplyAt)
        precondition(reopened.id != saved.id && reopened.isPinned && reopened.title == "План проекта")
        precondition(reopened.matches("ПЛАН") && reopened.matches("question") && !reopened.matches("absent"))
        reopened.rename(" \n ")
        reopened.togglePin()
        precondition(!reopened.isPinned && reopened.title == "Original question")
        let file = folder.appendingPathComponent("question.txt")
        try Data("пример".utf8).write(to: file)
        let content = try ChatStorage.readText(file)
        precondition(content == "пример")
        do { _ = try ChatStorage.readText(file, limit: 3); fatalError("oversized attachment") } catch {}
        let link = folder.appendingPathComponent("link.txt")
        try fs.createSymbolicLink(at: link, withDestinationURL: file)
        do { _ = try ChatStorage.readText(link); fatalError("linked attachment") } catch {}
        let blocks = ChatMarkup(source: "```swift\nlet n = 1\n```\nA | B\n---|---\n1|2").blocks()
        let equation = #"\frac{\sqrt{x^2 + y^2}}{t_1}"#
        let parsed = MathPart.parse(equation)!
        precondition(MathPart.inlineRuns(#"Площадь $S = \pi r^2$, точка $x_{10}$"#) == "Площадь S = π r², точка x₁₀")
        precondition(MathPart.inlineRuns("Pay $5 or $10") == "Pay $5 or $10")
        precondition(MathPart.inlineRuns("`$x^2$`") == "`$x^2$`")
        precondition(ChatMarkup(source: "$$\r\n\(equation)\r\n$$").blocks() == [.notation(equation, .formula(parsed))])
        precondition(ChatMarkup(source: "$$\(equation)$$").blocks() == [.notation(equation, .formula(parsed))])
        precondition(ChatMarkup(source: "$$\n\(equation)").blocks() == [.line("$$\n\(equation)")])
        for invalid in [#"\sqrt{"#, #"\frac{a}"#, #"\unknown{x}"#, "x^", "a}", String(repeating: "a", count: 1025)] {
            precondition(MathPart.parse(invalid) == nil)
        }
        let chain = "graph TD\nA[Киото] --> B\nB --> C[京都]"
        let graph = FlowChain(vertical: true, labels: ["Киото", "B", "京都"])
        precondition(ChatMarkup(source: "```mermaid\n\(chain)\n```").blocks() == [.notation(chain, .flow(graph))])
        precondition(ChatMarkup(source: "```mermaid\n\(chain)").blocks() == [.openCode("mermaid", chain)])
        let fork = "graph LR\nA --> B\nA --> C"
        precondition(ChatMarkup(source: "```mermaid\n\(fork)\n```").blocks() == [.code("mermaid", fork)])
        precondition(FlowChain.parse("graph LR;A --> B --> A") == nil)
        guard blocks.count == 2, case .code("swift", "let n = 1") = blocks[0],
              case .table(let table) = blocks[1], table.rows.count == 2 else { fatalError("Markdown") }
        let aligned = ChatMarkup(source: #"Name | Status | Count"# + "\n:---|:---:|---:\nA\\|B|OK|42").blocks()
        guard case .table(let columns) = aligned.first else { fatalError("Aligned table") }
        precondition(columns.columns == [.left, .center, .right] && columns.rows[1] == ["A|B", "OK", "42"])
        let header = "Name|Count\n---|---:"
        let longTable = header + (1...320).map { "\n項目|\($0)" }.joined()
        let pages = DocumentPages.split(longTable, code: false)
        precondition(pages.count == 3 && pages.allSatisfy { $0.hasPrefix(header) })
        let numbers = pages.flatMap { page -> [Int] in
            guard case .table(let t) = ChatMarkup(source: page).blocks().first else { fatalError("Missing header") }
            return t.rows.dropFirst().compactMap { Int($0[1]) }
        }
        precondition(numbers == Array(1...320))
        let boundary = DocumentPages.split(String(repeating: "line\n", count: 127) + header + "\nA|1" +
                                           String(repeating: "\ntext", count: 150), code: false)
        precondition(boundary.count == 3 && boundary[1].hasPrefix(header + "\nA|1"))
        let megabyte = String(repeating: "a", count: LocalDocument.maxInput)
        let codePages = DocumentPages.split(megabyte, code: true)
        precondition(codePages.joined() == megabyte && codePages.allSatisfy { $0.utf8.count <= 32768 })
        let fenced = DocumentPages.split("```swift\n" + String(repeating: "let x = 1\r\n", count: 300) + "```", code: false)
        precondition(fenced.count == 3 && fenced.allSatisfy { $0.hasPrefix("```swift\n") })
        let longLine = String(repeating: "🦊", count: 20000)
        precondition(DocumentPages.split(longLine, code: true).joined() == longLine)
        let prefix = "## Киото\r\n```swift\r\nlet city = \"京都 🦊\""
        let open = ChatMarkup(source: prefix).blocks()
        precondition(open == [.line("## Киото"), .openCode("swift", "let city = \"京都 🦊\"")])
        let closed = ChatMarkup(source: prefix + "\r\n```\r\nA|B\r\n---|---\r\n1|2").blocks()
        precondition(closed == [.line("## Киото"), .code("swift", "let city = \"京都 🦊\""),
                                .table(MarkdownTable(rows: [["A", "B"], ["1", "2"]], columns: [.left, .left]))])
        for (language, sample) in [("Python", "def f(): return '#🍏' # note\r\n"),
                                   ("rs", "fn main() { let n = 42; }"),
                                   ("Swift", "let s = \"// текст\" // comment")] {
            let styled = CodePreview.render(sample, language: language, dark: true)
            precondition(String(styled.characters).utf8.elementsEqual(sample.utf8))
            let light = CodePreview.render(sample, language: language, dark: false)
            precondition(styled.runs.first?.foregroundColor != nil && light.runs.first?.foregroundColor != nil)
            precondition(styled.runs.first?.foregroundColor != light.runs.first?.foregroundColor)
            let raw = ChatMarkup(source: sample, codeLanguage: language).blocks()
            guard case .code(_, let value) = raw.first, value == sample else { fatalError("raw code") }
        }
        for goal in SmartSelect.Goal.allCases {
            for mode in SmartSelect.Mode.allCases {
                let choices = SmartSelect.rank(ram: 36*gib, available: 20*gib, disk: 25*gib, cores: 32, goal: goal, mode: mode)
                precondition(Set(choices.map(\.id)).count == 3 && choices.first?.fits == true)
                let blocked = SmartSelect.rank(ram: 8*gib, available: 5*gib, disk: 25*gib, cores: 8, goal: goal, mode: mode)
                precondition(!blocked.contains(where: \.fits))
            }
        }
        print("History, attachment limits, Markdown and 20 goal/mode pairs passed")
    }

    static func checkUpdates() async throws {
        precondition(StudioUpdate.currentTag("ZUN 0.1.0-alpha.3") == "v0.1.0-alpha.3")
        precondition(StudioUpdate.currentTag("ZUN Studio 0.1.0-alpha.2") == "v0.1.0-alpha.2")
        precondition(StudioUpdate.currentTag("Other v0.1.0") == nil)
        precondition(StudioUpdate.currentTag("ZUN v0.1.0/../../other") == nil)
        func entry(_ version: String, draft: Bool = false, complete: Bool = true, preview: Bool = false) -> [String: Any] {
            let names = ["ZUN-\(version)-macos-arm64.zip", "ZUN-Studio-\(version)-macos-arm64.zip"] + (complete ? ["SHA256SUMS.txt"] : [])
            return ["tag_name": "v" + version, "draft": draft, "prerelease": preview,
                    "assets": names.map { ["state": "uploaded", "name": $0] }]
        }
        let feed = try JSONSerialization.data(withJSONObject: [
            entry("0.1.0-alpha.10"), entry("0.1.0-alpha.9"), entry("0.1.0-alpha.11", draft: true),
            entry("0.1.0", complete: false), entry("1.0.0/../../other")
        ])
        let update = try StudioUpdate.newest(feed, current: "v0.1.0-alpha.2", skipped: nil)
        precondition(update?.download?.absoluteString ==
            "https://github.com/NESHTAT/zun/releases/download/v0.1.0-alpha.10/ZUN-0.1.0-alpha.10-macos-arm64.zip")
        let skipped = try StudioUpdate.newest(feed, current: "v0.1.0-alpha.2", skipped: update?.tag_name)
        let same = try StudioUpdate.newest(feed, current: "v0.1.0-alpha.10", skipped: nil)
        let stable = try StudioUpdate.newest(feed, current: "v0.0.9", skipped: nil)
        precondition(skipped == nil && same == nil && stable == nil)
        let preview = try JSONSerialization.data(withJSONObject: [entry("1.0.0", preview: true)])
        let excluded = try StudioUpdate.newest(preview, current: "v0.1.0", skipped: nil)
        precondition(excluded == nil)
        let final = try StudioUpdate.newest(JSONSerialization.data(withJSONObject: [entry("0.1.0")]),
                                            current: "v0.1.0-alpha.10", skipped: update?.tag_name)
        precondition(final?.version == "0.1.0")
        var fixture = entry("1.0.0")
        fixture["assets"] = [["state":"uploaded","name":"ZUN-1.0.0-macos-arm64.zip","size":3,
                              "digest":"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"]]
        let archive = try JSONDecoder().decode(StudioUpdate.self, from: JSONSerialization.data(withJSONObject: fixture))
        fixture["body"] = "Intro\r\n### English\r\nNew features\r\n### Русский\r\nНовые функции"
        let bilingual = try JSONDecoder().decode(StudioUpdate.self, from: JSONSerialization.data(withJSONObject: fixture))
        precondition(bilingual.notes(inRussian: true) == "Новые функции")
        precondition(bilingual.notes(inRussian: false) == "New features")
        let cached = try JSONEncoder().encode([update!])
        let restored = try StudioUpdate.newest(cached, current: "v0.1.0-alpha.9", skipped: nil)
        precondition(restored?.version == "0.1.0-alpha.10")
        precondition(restored?.package == nil)
        let complete = StudioUpdate(tag_name: archive.tag_name, draft: false, prerelease: false,
            body: nil, assets: archive.assets + [.init(name: "SHA256SUMS.txt", state: "uploaded", digest: nil, size: nil)])
        let valid = try JSONEncoder().encode([complete])
        let direct = try await StudioUpdate.fetch { source in
            precondition(source == .site)
            return valid
        }
        precondition(direct.source == .site)
        for bad in [Data("<html>".utf8), Data("[]".utf8), cached] {
            let fallback = try await StudioUpdate.fetch { $0 == .site ? bad : valid }
            precondition(fallback.source == .github)
        }
        do {
            _ = try await StudioUpdate.fetch { source in
                precondition(source == .site)
                throw CancellationError()
            }
            preconditionFailure("Cancellation ignored")
        } catch is CancellationError {}
        do {
            _ = try await StudioUpdate.fetch { _ in throw URLError(.timedOut) }
            preconditionFailure("Offline check succeeded")
        } catch URLError.timedOut {}
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data("abc".utf8).write(to: temp)
        try archive.verifyArchive(temp)
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: downloads) }
        let folder = "ZUN-1.0.0-ABC12345"
        let directory = downloads.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let zip = directory.appendingPathComponent(archive.filename)
        try FileManager.default.copyItem(at: temp, to: zip)
        precondition(archive.savedArchive(in: downloads, folder: folder) == zip)
        precondition(archive.savedArchive(in: downloads, folder: "../" + folder) == nil)
        try Data("abd".utf8).write(to: zip)
        precondition(archive.savedArchive(in: downloads, folder: folder) == nil)
        try FileManager.default.removeItem(at: zip)
        try FileManager.default.createSymbolicLink(at: zip, withDestinationURL: temp)
        precondition(archive.savedArchive(in: downloads, folder: folder) == nil)
        for invalid in ["abd", "ab"] {
            try Data(invalid.utf8).write(to: temp)
            do { try archive.verifyArchive(temp); preconditionFailure("Accepted a corrupt archive") }
            catch URLError.cannotDecodeContentData {}
        }
        print("Release selection, channel, skip and pinned ZIP URL passed")
    }

    private static func checkMacLaunchPlans() {
        // Synthetic snapshots only: no files, processes, model downloads or GPU work.
        let machines: [(ram: Int64, free: Int64, cores: Int?)] = [
            (8, 5, 7), (8, 7, 8), (16, 10, 10), (18, 12, 14), (24, 16, 10),
            (32, 22, 16), (36, 21, 32), (48, 34, 20), (64, 40, 40),
            (96, 65, 38), (128, 90, 40), (64, 40, nil)
        ]
        let choose = SmartSelect.Mode.autoChoice
        let ac = choose(false, true, false, nil, nil).mode
        let battery = choose(false, true, true, nil, nil).mode
        precondition(ac == .balance && battery == .eco)
        precondition(choose(true, true, false, nil, nil) == .lowPower)
        precondition(choose(false, false, false, nil, nil) == .warm)
        let baseline = [Processor(active: 10, total: 20), Processor(active: 0, total: 10)]
        let busy = [Processor(active: 30, total: 40), Processor(active: 10, total: 30)]
        let load = Processor.utilization(from: baseline, to: busy)
        precondition(load == 0.75 && choose(false, true, false, 1, load) == .cpu)
        precondition(choose(false, true, false, 1, 0.749) == .balanced)
        precondition(choose(false, true, false, 0.999, nil) == .memory)
        precondition(Processor.utilization(from: baseline, to: baseline) == nil)
        precondition(Processor.utilization(from: busy, to: baseline) == nil)
        precondition(Processor.utilization(from: baseline, to: []) == nil)
        for manual in [SmartSelect.Mode.balance, .eco, .performance] {
            precondition(manual.launchChoice(marginGiB: 0, cpu: 1) == nil && manual.resolved == manual)
        }
        var checked = 0
        for mac in machines {
            for goal in SmartSelect.Goal.allCases {
                for mode in [ac, battery, .performance] {
                    let free = mac.free * gib
                    let options = SmartSelect.rank(ram: mac.ram * gib, available: free, disk: 64 * gib,
                                                   cores: mac.cores, goal: goal, mode: mode)
                    precondition(options.count == 3 && Set(options.map(\.id)).count == 3)
                    for option in options {
                        let asset = option.variant.asset
                        let file = URL(fileURLWithPath: "/\(option.variant.folder)/\(asset.name)")
                        let model = GGUFModel(file: file, size: asset.size, museGlimmer: false)
                        let plan = model.estimate(available: free)
                        precondition(option.fits == (plan.status == "PREFLIGHT_OK"))
                        precondition(option.headroom == free - model.budget(context: 4096))
                        precondition(plan.memory_estimate?.scenarios.first?.context == 4096)
                        guard option.fits else { continue }
                        let args = model.arguments(alias: "test", mode: mode)
                        func value(_ key: String) -> String {
                            guard let i = args.firstIndex(of: key), i + 1 < args.count else { fatalError(key) }
                            return args[i + 1]
                        }
                        precondition(value("--model") == file.path && value("--host") == "127.0.0.1")
                        precondition(value("--api-key-file") == "/dev/stdin" && args.contains("--no-slots"))
                        precondition(value("--ctx-size") == "4096" && value("--parallel") == "1")
                        precondition(args.contains("--offline") && args.contains("--no-agent"))
                        precondition(value("--threads") == (mode == .eco ? "1" : "2"))
                        precondition(value("--ubatch-size") == (mode == .eco ? "32" : mode == .performance ? "128" : "64"))
                        // Other applications can consume the headroom between selection and launch.
                        let depleted = GGUFModel.budget(asset.size) - 1
                        precondition(model.estimate(available: depleted).status == "BLOCKED")
                        let revised = SmartSelect.rank(ram: mac.ram * gib, available: depleted, disk: 64 * gib,
                                                      cores: mac.cores, installed: [model], keeping: option.id,
                                                      goal: goal, mode: mode)
                        precondition(revised.first(where: { $0.id == option.id })?.fits == false)
                    }
                    if mac.cores == nil && mode == .balance && goal == .chat {
                        precondition(options.first?.title == "Qwen3-4B-Q4_K_M")
                        precondition(options.contains { $0.title.hasPrefix("Qwen3-32B") && $0.fits })
                    }
                    checked += 1
                }
            }
        }
        print("Synthetic Mac profiles:", machines.count, "selection and launch plans:", checked)
    }

    private static func checkLocalCandidates() async throws {
        let variants = SmartSelect.candidates
        let fs = FileManager.default
        let dir = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        func model(_ index: Int, folder: String = "") -> GGUFModel {
            let asset = variants[index].asset
            return GGUFModel(file: dir.appendingPathComponent(folder).appendingPathComponent(asset.name.lowercased()),
                             size: asset.size, museGlimmer: false)
        }
        let manual = model(3)
        let local = SmartSelect.rank(ram: 36*gib, available: 21*gib, disk: 40*gib, cores: 32, installed: [manual])
        precondition(local.first?.local.fileID == manual.id && local.first?.fits == true)
        precondition(local.contains { $0.id == variants[4].asset.hash && $0.fits })
        let full = SmartSelect.rank(ram: 36*gib, available: 21*gib, disk: 0, cores: 32, installed: [manual])
        precondition(full.filter(\.fits).map(\.id) == [variants[3].asset.hash])
        let tiny = SmartSelect.rank(ram: 36*gib, available: 21*gib, disk: 40*gib, cores: 32, installed: [model(0)])
        precondition(tiny.first?.id == variants[4].asset.hash && tiny.contains { $0.local.fileID != nil })
        let duplicate = model(3, folder: "other")
        let managed = model(3, folder: variants[3].folder)
        precondition(SmartSelect.localMatch(variants[3], in: [manual, duplicate]) == .conflict)
        precondition(SmartSelect.localMatch(variants[3], in: [manual, managed]) == .candidate(managed.id))
        let wrong = GGUFModel(file: manual.file, size: manual.size - 1, museGlimmer: false)
        let conflict = SmartSelect.rank(ram: 36*gib, available: 21*gib, disk: 40*gib, cores: 32,
                                        installed: [wrong], keeping: variants[3].asset.hash)
        precondition(conflict.first(where: { $0.local == .conflict })?.fits == false)

        // A tiny GGUF header is enough to exercise the real file checks without loading weights.
        var data = Data("GGUF".utf8) + Data(repeating: 0, count: 20)
        data[4] = 3
        data[8] = 1
        let file = dir.appendingPathComponent("fixture.gguf")
        try data.write(to: file)
        let asset = InklingSource.Asset(name: file.lastPathComponent, size: Int64(data.count),
                                        hash: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        try await Catalog.verifyExisting(file, asset: asset)
        let link = dir.appendingPathComponent("link.gguf")
        try fs.createSymbolicLink(at: link, withDestinationURL: file)
        do { try await Catalog.verifyExisting(link, asset: asset); fatalError("accepted symbolic link") }
        catch InklingSource.Failure.integrity {}
        data[23] = 1
        try data.write(to: file)
        do { try await Catalog.verifyExisting(file, asset: asset); fatalError("accepted changed file") }
        catch InklingSource.Failure.integrity {}
        let retained = try Data(contentsOf: file)
        precondition(retained == data)
        // Keep the entire inspected header unchanged; edit only the final byte.
        data.append(Data(repeating: 0, count: 16 << 10))
        try data.write(to: file)
        let selected = try GGUFModel.inspect(file)
        try selected.validate()
        print("GGUF identity: initial selection validated")
        try data.write(to: file, options: .atomic)
        do { try selected.validate(); fatalError("accepted replacement GGUF") }
        catch InklingSource.Failure.integrity {}
        let replacement = try GGUFModel.inspect(file)
        try replacement.validate()
        print("GGUF identity: replacement validated after refresh")
        let writer = try FileHandle(forWritingTo: file)
        try writer.seek(toOffset: UInt64(data.count - 1))
        try writer.write(contentsOf: Data([1]))
        try writer.close()
        try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123456789)], ofItemAtPath: file.path)
        do { try replacement.validate(); fatalError("accepted edited GGUF") }
        catch InklingSource.Failure.integrity {}
        guard let refreshed = GGUFModel.scan(dir).first(where: {
            $0.file.standardizedFileURL == file.standardizedFileURL
        }) else { fatalError("Missing GGUF after rescan") }
        precondition(refreshed.stamp?.weights.inode == replacement.stamp?.weights.inode && refreshed.size == replacement.size)
        try refreshed.validate()
        print("GGUF identity: unchanged, atomic replacement, same-size edit and rescan passed")
        try await checkModelImport(in: dir)
        print("Local selection: manual, managed, disk full, conflict, symlink and changed checksum passed")
    }

    private static func checkModelImport(in folder: URL) async throws {
        let url = folder.appendingPathComponent("example.gguf")
        var fixture = Data("GGUF".utf8)
        func number(_ value: UInt64, _ count: Int = 8) {
            withUnsafeBytes(of: value.littleEndian) { fixture.append(contentsOf: $0.prefix(count)) }
        }
        func string(_ value: String) {
            number(UInt64(value.utf8.count))
            fixture.append(contentsOf: value.utf8)
        }
        number(3, 4)
        number(1)
        number(4)
        for key in ["custom.a", "custom.b"] {
            string(key)
            number(4, 4)
            number(1, 4)
        }
        string("general.architecture")
        number(8, 4)
        string("qwen3")
        string("tokenizer.ggml.tokens")
        number(9, 4)
        number(8, 4)
        number(2)
        string("α")
        string("β")
        string("weight")
        number(2, 4)
        number(256)
        let rows = fixture.count
        number(2)
        number(12, 4)
        number(0)
        fixture.append(Data(repeating: 0, count: (32 - fixture.count % 32) % 32 + 288))
        try fixture.write(to: url)
        let item = try await ModelImport.inspect(url)
        precondition(item.gguf?.id == url.path && item.size == fixture.count)
        for (field, byte) in [("custom.b", UInt8(97)), ("custom.b", 0), ("custom.b", 255),
                              ("qwen3", 0), ("qwen3", 255), ("weight", 0), ("weight", 255)] {
            var changed = fixture
            let range = changed.range(of: Data(field.utf8))!
            changed[range.upperBound - 1] = byte
            try changed.write(to: url)
            do { _ = try await ModelImport.inspect(url); fatalError("Accepted ambiguous GGUF field: \(field)") }
            catch InklingSource.Failure.integrity {}
        }
        // Tokenizer values are opaque, not directory identifiers.
        var valid = fixture
        let token = valid.range(of: Data("α".utf8))!
        valid.replaceSubrange(token, with: [0xff, 0])
        let tensor = valid.range(of: Data("weight".utf8))!
        valid.replaceSubrange(tensor, with: "вес".utf8)
        try valid.write(to: url)
        _ = try await ModelImport.inspect(url)
        print("GGUF import: duplicate key, NUL, invalid UTF-8, Unicode tensor and opaque token passed")
        try fixture.write(to: url)
        let link = folder.appendingPathComponent("alias.gguf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let linked = try? await ModelImport.inspect(link)
        precondition(linked == nil)
        for name in ["mmproj-fake.gguf", "model-00001-of-00002.gguf", "model.gguf.part"] {
            let invalid = folder.appendingPathComponent(name)
            try fixture.write(to: invalid)
            let rejected = try? await ModelImport.inspect(invalid)
            precondition(rejected == nil)
        }
        try fixture.dropLast().write(to: url)
        let first = try? await ModelImport.inspect(url)
        precondition(first == nil)
        fixture[rows + 7] = 255
        try fixture.write(to: url)
        let second = try? await ModelImport.inspect(url)
        precondition(second == nil)
    }

    static func checkDownloadConflicts() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let variant = SmartSelect.candidates[0]
        let asset = variant.asset
        let folder = root.appendingPathComponent(variant.folder)
        let partial = WeightTransfer.path(root, asset)
        let other = root.appendingPathComponent("other")
        func choice(_ disk: Int64 = 8*gib, installed: [GGUFModel] = []) -> SmartSelect.Option {
            SmartSelect.rank(ram: 8*gib, available: 7*gib, disk: disk, cores: 8, root: root,
                             installed: installed, keeping: asset.hash).first { $0.id == asset.hash }!
        }
        precondition(choice().fits && !fs.fileExists(atPath: root.path))
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        try fs.createSymbolicLink(at: folder, withDestinationURL: other)
        precondition(choice().local == .conflict && !choice().fits)
        try fs.removeItem(at: folder)
        try fs.createDirectory(at: folder, withIntermediateDirectories: false)
        precondition(!choice().fits)
        let model = GGUFModel(file: folder.appendingPathComponent(asset.name), size: asset.size, museGlimmer: false)
        precondition(choice(0, installed: [model]).local.fileID == model.id && choice(0, installed: [model]).fits)
        try fs.removeItem(at: folder)
        let prefix = Data("saved".utf8)
        try prefix.write(to: partial)
        try fs.linkItem(at: partial, to: other)
        precondition(choice().local == .conflict && !choice().fits)
        try fs.removeItem(at: other)
        let boundary = asset.size - Int64(prefix.count) + 2*gib
        precondition(!choice(boundary).fits && choice(boundary + 1).fits)
        precondition((try? Data(contentsOf: partial)) == prefix)
        print("GGUF ranking: missing root, occupied folder, dangling link, hard link, reuse and resume passed")
    }

    static func checkInstallConflicts() async throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let bytes = Data("GGUF".utf8) + Data([3,0,0,0,1]) + Data(repeating: 0, count: 15)
        let asset = InklingSource.Asset(name: "tiny.gguf", size: Int64(bytes.count),
            hash: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let variant = GGUFVariant(repo: "example/tiny", revision: String(repeating: "a", count: 40),
                                  path: asset.name, asset: asset)
        let target = root.appendingPathComponent(variant.folder)
        let partial = WeightTransfer.path(root, asset)
        let replacement = Data(repeating: 42, count: bytes.count)
        for mode in ["cancel", "pause", "replace", "appear", "active", "active-replace"] {
            if mode != "appear" { try bytes.write(to: partial) }
            let pause = InklingSource.Pause()
            let task = Task {
                try await InklingSource.install(at: root, variant: variant, pause: pause) { _ in
                    // First progress follows preflight; the next holds the file lock.
                    if mode.hasPrefix("active") {
                        let fd = open(partial.path, O_RDONLY | O_NONBLOCK | O_EXLOCK)
                        if fd >= 0 { close(fd); return }
                        precondition(errno == EWOULDBLOCK)
                    }
                    if mode.hasSuffix("replace") || mode == "appear" {
                        try! replacement.write(to: partial, options: .atomic)
                    }
                    if mode == "pause" { pause.request() }
                    withUnsafeCurrentTask { $0!.cancel() }
                }
            }
            do { try await task.value; fatalError("Installed cancelled transfer") }
            catch is CancellationError {}
            let saved = try? Data(contentsOf: partial)
            if mode == "cancel" || mode == "active" { precondition(saved == nil) }
            else {
                precondition(saved == (mode == "pause" ? bytes : replacement), "Lost partial: \(mode)")
                try fs.removeItem(at: partial)
            }
        }
        print("Offline cancellation: cancel, pause, replacement, late file and locked transfer passed")
        try bytes.write(to: partial)
        let missing = root.appendingPathComponent("missing")
        try fs.createSymbolicLink(at: target, withDestinationURL: missing)
        do {
            try await InklingSource.install(at: root, variant: variant, pause: .init()) { _ in
                fatalError("Started transfer with occupied target")
            }
            fatalError("Accepted dangling symlink")
        } catch InklingSource.Failure.exists {}
        let link = try fs.destinationOfSymbolicLink(atPath: target.path)
        precondition(link == missing.path && (try? Data(contentsOf: partial)) == bytes)
        try fs.removeItem(at: target)
        do {
            try await InklingSource.install(at: root, variant: variant, pause: .init()) { _ in
                // Progress starts after preflight, before the verified partial moves.
                precondition(mkdir(target.path, 0o700) == 0 || errno == EEXIST)
            }
            fatalError("Replaced a late directory")
        } catch InklingSource.Failure.exists {}
        let files = try fs.contentsOfDirectory(atPath: target.path)
        precondition(files.isEmpty && (try? Data(contentsOf: partial)) == bytes)
        try fs.removeItem(at: target)
        try await InklingSource.install(at: root, variant: variant, pause: .init()) { _ in }
        let installed = try Data(contentsOf: target.appendingPathComponent(asset.name))
        precondition(installed == bytes && !fs.fileExists(atPath: partial.path))
        print("Offline install: dangling link, late directory, restored partial and retry passed")
    }

    static func checkSmartSelect() async throws {
        try checkDownloadConflicts()
        try await checkInstallConflicts()
        checkMacLaunchPlans()
        let small = SmartSelect.rank(ram: 8*gib, available: 7*gib, disk: 8*gib, cores: 8)
        let large = SmartSelect.rank(ram: 36*gib, available: 21*gib, disk: 30*gib, cores: 32)
        precondition(small.count == 3 && large.count == 3)
        precondition(small.first?.title == "Qwen3-0.6B-Q8_0" && small.first?.fits == true)
        precondition(large.first?.title == "Qwen3-14B-Q4_K_M" && large.first?.fits == true)
        precondition(Set(large.map(\.id)).count == 3)
        for variant in SmartSelect.candidates {
            precondition(variant.asset.resumable && variant.revision.count == 40)
            precondition(GGUFVariant.validPath(variant.path) && variant.path == variant.asset.name)
        }
        let unknown = SmartSelect.rank(ram: 16*gib, available: nil, disk: 50*gib, cores: nil)
        precondition(!unknown.contains(where: \.fits))
        let full = SmartSelect.rank(ram: 36*gib, available: 20*gib, disk: 2*gib, cores: 32)
        precondition(!full.contains(where: \.fits))
        let first = SmartSelect.candidates[0].asset
        let edge = SmartSelect.rank(ram: 8*gib, available: GGUFModel.budget(first.size),
                                    disk: first.size + 2*gib + 1, cores: 8)
        precondition(edge.filter(\.fits).count == 1)
        let local = GGUFModel(file: URL(fileURLWithPath: "/GGUF-\(first.hash)/\(first.name)"),
                              size: first.size, museGlimmer: false)
        let reuse = SmartSelect.rank(ram: 8*gib, available: 7*gib, disk: 0, cores: 8, installed: [local])
        precondition(reuse.first?.fits == true && reuse.filter(\.fits).count == 1)
        let short = SmartSelect.rank(ram: 8*gib, available: GGUFModel.budget(first.size) - 1,
                                     disk: 0, cores: 8, installed: [local])
        precondition(!short.contains(where: \.fits))
        for free in [5, 40] {
            for candidate in SmartSelect.candidates {
                let fresh = SmartSelect.rank(ram: 64*gib, available: Int64(free)*gib, disk: 64*gib,
                                             cores: 40, keeping: candidate.asset.hash)
                precondition(fresh.count == 3 && Set(fresh.map(\.id)).count == 3)
                precondition(fresh.first(where: { $0.id == candidate.asset.hash })?.fits == (free == 40))
            }
        }
        for (total, free, cores, expected) in [(8, 5, 8, ""), (8, 7, 8, "0.6"), (16, 10, 12, "4"),
                                               (24, 13, 16, "8"), (36, 21, 32, "14"), (64, 40, 40, "32")] {
            let choices = SmartSelect.rank(ram: Int64(total)*gib, available: Int64(free)*gib, disk: 64*gib, cores: cores)
            precondition(Set(choices.map(\.id)).count == 3)
            let pick = choices.first(where: \.fits)?.title
            precondition(expected.isEmpty ? pick == nil : pick?.hasPrefix("Qwen3-\(expected)B-") == true)
            print("RAM/free/GPU:", total, free, cores, "pick:", pick ?? "none")
        }
        for cores in [nil, 12, 32] as [Int?] {
            let choices = SmartSelect.rank(ram: 64*gib, available: 40*gib, disk: 64*gib, cores: cores)
            precondition(choices.contains { $0.title.hasPrefix("Qwen3-32B") && $0.fits })
        }
        precondition(!StarterRuntime.trusted(URLRequest(url: URL(string: "https://github.com.invalid/")!)))
        precondition(!StarterRuntime.trusted(URLRequest(url: URL(string: "http://github.com/")!)))
        let fs = FileManager.default
        let dir = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        let snapshot = SmartSelect.snapshot(root: dir.appendingPathComponent("Models"))
        precondition(snapshot.options.count == 3 && snapshot.disk != nil)
        print("Smart Select:", snapshot.chip, "GPU cores:", snapshot.gpuCores ?? 0, "options:", snapshot.options.map(\.title))
        let bad = dir.appendingPathComponent("invalid.tgz")
        try Data([0]).write(to: bad)
        do { try await StarterRuntime.install(bad, in: dir); fatalError("accepted wrong archive") }
        catch InklingSource.Failure.integrity {}
        if let source = ProcessInfo.processInfo.environment["ZUN_TEST_LLAMA_ARCHIVE"] {
            let archive = URL(fileURLWithPath: source)
            let before = try fs.contentsOfDirectory(atPath: dir.path).sorted()
            do {
                try await StarterRuntime.install(archive, in: dir, extractionTimeout: .zero)
                fatalError("Accepted expired extraction")
            } catch let error as URLError where error.code == .timedOut {}
            let after = try fs.contentsOfDirectory(atPath: dir.path).sorted()
            precondition(after == before, "Incomplete runtime or staging directory left behind")
            try await StarterRuntime.install(archive, in: dir)
            let installed = dir.appendingPathComponent("llama-b13521")
            try StarterRuntime.verify(installed)
            do { try await StarterRuntime.install(archive, in: dir); fatalError("overwrote runtime") }
            catch InklingSource.Failure.exists {}
            try fs.moveItem(at: installed.appendingPathComponent("libllama.dylib"),
                            to: dir.appendingPathComponent("moved-link"))
            do { try StarterRuntime.verify(installed); fatalError("accepted missing library") }
            catch InklingSource.Failure.integrity {}
            print("Pinned runtime timeout, cleanup, retry, integrity, missing library and no overwrite passed")
        }
    }

    @MainActor static func checkChatTimingAndHistory() throws {
        let turns = [Message(role: "user", content: "q1"),
                     Message(role: "assistant", content: "a1", reasoning: "hidden"),
                     Message(role: "user", content: "q2")]
        let encoded = try JSONEncoder().encode(turns)
        let json = try JSONDecoder().decode([[String: String]].self, from: encoded)
        precondition(json == [
            ["role": "user", "content": "q1"],
            ["role": "assistant", "content": "a1"],
            ["role": "user", "content": "q2"]])

        let t = ContinuousClock.now
        let cold = Runtime.ColdStart(submittedAt: t,
            runAt: t.advanced(by: .milliseconds(250)),
            readyAt: t.advanced(by: .milliseconds(1500)))
        let durations = cold.durations(firstTextAt: t.advanced(by: .milliseconds(2250)))
        precondition(durations.ready == 1.5 && durations.launch == 1.25)
        precondition(durations.first == 2.25)
        precondition(cold.durations(firstTextAt: nil).first == nil)
    }

    @MainActor private static func checkStream() async throws {
        for separator in ["\n", "\r\n", "\r"] {
            var framing = Completion.EventFrames()
            var parsed = Completion.Stream()
            var answer = ""
            let wire = [": ping", "", "data: {\"choices\":", "data: [{\"delta\":{\"content\":\"🦊\"}}]}",
                        "", "data: [DONE]", ""].joined(separator: separator)
            for byte in wire.utf8 {
                if let event = try framing.push(byte) {
                    answer += try parsed.consume(event)?.content ?? ""
                }
            }
            precondition(answer == "🦊" && !parsed.done)
            for byte in separator.utf8 {
                if let event = try framing.push(byte) { _ = try parsed.consume(event) }
            }
            try parsed.validate(hasAnswer: true, hasReasoning: false, limit: 64)
        }
        let reply = LiveReply()
        var stream = Completion.Stream()
        let code = "```swift\nprint(\"👩‍💻\")\n```"
        let expected = "Привет!\n" + code
        let frames = [
            ": heartbeat",
            #"data: {"choices":[{"delta":{"reasoning_content":"private"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"Привет!\n```swift\nprint(\"👩"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"\u200d💻\")\n```"},"finish_reason":"stop"}]}"#,
            #"data: {"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":8,"prompt_tokens_details":{"cached_tokens":7,"zun":{"ttft_s":0.115,"prefill_tps":1240,"decode_tps":73.625}},"spec_verify_ct":3}}"#
        ]
        for line in frames {
            if let delta = try stream.consume(line) {
                reply.reasoning += delta.reasoning_content ?? ""
                reply.append(delta.content ?? "")
            }
        }
        precondition(reply.interruptedText == expected && reply.reasoning == "private")
        precondition(stream.usage?.completion_tokens == 8)
        precondition(stream.usage?.decodeRate == 73.625 && stream.usage?.engine?.first == 0.115)
        precondition(stream.usage?.engine?.prefill == 1240)
        var mlxStream = Completion.Stream()
        _ = try mlxStream.consume(#"data: {"choices":[],"usage":{"prompt_tokens":50,"completion_tokens":12,"time_to_first_token":0.31,"time_to_first_visible_token":0.48,"prompt_tokens_per_second":715.2,"generation_tokens_per_second":58.4}}"#)
        precondition(mlxStream.usage?.decodeRate == 58.4 && mlxStream.usage?.engineFirst == 0.31)
        precondition(mlxStream.usage?.prefillRate == 715.2)
        var mixed = Completion.Stream()
        _ = try mixed.consume(#"data: {"usage":{"prompt_tokens":50,"completion_tokens":12,"prompt_tokens_details":{"zun":{"decode_tps":71,"ttft_s":"unknown"}},"time_to_first_token":0.4,"prompt_tokens_per_second":"n/a","generation_tokens_per_second":58.4}}"#)
        precondition(mixed.usage?.decodeRate == 71 && mixed.usage?.engineFirst == 0.4 && mixed.usage?.prefillRate == nil)
        for stats in [#"{"decode_tps":-1}"#, #"{"decode_tps":"unknown"}"#, "null"] {
            var fallback = Completion.Stream()
            _ = try fallback.consume("data: {\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":8,\"prompt_tokens_details\":{\"cached_tokens\":7,\"zun\":\(stats)}}}")
            precondition(fallback.usage?.decodeRate == nil && fallback.usage?.prompt_tokens_details?.cached_tokens == 7)
        }
        precondition(stream.usage?.spec_verify_ct == 3 && stream.usage?.prompt_tokens_details?.cached_tokens == 7)
        func mustFail(_ action: () throws -> Void) {
            do { try action(); preconditionFailure("Accepted an invalid stream") } catch {}
        }
        mustFail { try stream.validate(hasAnswer: true, hasReasoning: true, limit: 64) }
        _ = try stream.consume("data: [DONE]")
        try stream.validate(hasAnswer: true, hasReasoning: true, limit: 64)
        mustFail { _ = try stream.consume("data: [DONE]") }
        await reply.finish()
        precondition(reply.visible == expected && String(reply.frame.characters) == expected)
        reply.reset()
        let burst = String(repeating: code, count: 160)
        reply.append(burst)
        precondition(burst.hasPrefix(reply.visible) && burst.count - reply.visible.count <= 24)
        reply.append("\nПродолжение")
        reply.stop()
        precondition(reply.interruptedText == burst + "\nПродолжение")
        // Stop before the next display frame: keep all received text, never reasoning.
        let cancelled = Runtime()
        cancelled.draft = "Fixture"
        cancelled.asking = true
        cancelled.liveReply.reasoning = "private"
        cancelled.liveReply.append(burst)
        cancelled.liveReply.append("\nПоследняя строка 🦊")
        cancelled.cancelAnswer()
        precondition(cancelled.interrupted == burst + "\nПоследняя строка 🦊")
        precondition(cancelled.interruptedPrompt == "Fixture" && cancelled.draft == "Fixture")
        precondition(!cancelled.asking && cancelled.messages.isEmpty && cancelled.session.requests == 0)
        cancelled.liveReply.reset()
        cancelled.asking = true
        cancelled.liveReply.reasoning = "private"
        cancelled.liveReply.append(" \n\t")
        cancelled.cancelAnswer()
        precondition(cancelled.interrupted.isEmpty && cancelled.interruptedPrompt.isEmpty)
        reply.reset()
        reply.append("Следующий ответ")
        await reply.finish()
        precondition(reply.visible == "Следующий ответ" && reply.reasoning.isEmpty)

        for reason in ["length", "error", "cancelled", "tool_calls"] {
            var partial = Completion.Stream()
            _ = try partial.consume(#"data: {"choices":[{"finish_reason":"\#(reason)"}]}"#)
            mustFail { _ = try partial.consume(frames[2]) }
            _ = try partial.consume("data:[DONE]")
            mustFail { try partial.validate(hasAnswer: true, hasReasoning: false, limit: 64) }
            mustFail { try partial.validate(hasAnswer: false, hasReasoning: true, limit: 64) }
        }
        var legacy = Completion.Stream()
        _ = try legacy.consume(frames[2])
        _ = try legacy.consume(#"data: {"choices":[],"usage":{"prompt_tokens":-1,"completion_tokens":1}}"#)
        precondition(legacy.usage == nil)
        _ = try legacy.consume("data:[DONE]")
        try legacy.validate(hasAnswer: true, hasReasoning: false, limit: 64)
        mustFail { try legacy.validate(hasAnswer: false, hasReasoning: false, limit: 64) }
        var broken = Completion.Stream()
        mustFail { _ = try broken.consume("data: {") }
        mustFail { _ = try broken.consume(#"data: {"choices":"invalid","usage":{"prompt_tokens":4,"completion_tokens":2}}"#) }
        mustFail { _ = try broken.consume(#"data: {"error":{"message":"failed"},"choices":[],"timings":"unknown"}"#) }
        var diagnostics = Completion.Stream()
        let content = try diagnostics.consume(#"data: {"choices":[{"delta":{"content":"OK"},"finish_reason":"stop"}],"usage":{"prompt_tokens":"missing"},"timings":"unknown"}"#)
        precondition(content?.content == "OK" && diagnostics.usage == nil && diagnostics.timings == nil)
        _ = try diagnostics.consume(#"data: {"usage":{"prompt_tokens":12,"completion_tokens":"n/a"}}"#)
        precondition(diagnostics.usage == nil)
        _ = try diagnostics.consume(#"data: {"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":4,"spec_verify_ct":-1,"prompt_tokens_details":{"cached_tokens":"unknown","zun":{"decode_tps":54.25}}}}"#)
        _ = try diagnostics.consume("data: [DONE]")
        try diagnostics.validate(hasAnswer: true, hasReasoning: false, limit: 64)
        precondition(diagnostics.usage?.completion_tokens == 4 && diagnostics.usage?.decodeRate == 54.25)
        precondition(diagnostics.usage?.spec_verify_ct == nil && diagnostics.usage?.prompt_tokens_details?.cached_tokens == nil)
        for cached in [-1, 0, 12, 13] {
            var sample = Completion.Stream()
            _ = try sample.consume(#"data: {"usage":{"prompt_tokens":12,"completion_tokens":4,"prompt_tokens_details":{"cached_tokens":\#(cached),"zun":{"decode_tps":54.25}}},"timings":{"prompt_ms":"n/a","predicted_n":4,"predicted_per_second":49}}"#)
            precondition(sample.usage?.prompt_tokens == 12 && sample.usage?.decodeRate == 54.25)
            precondition(sample.usage?.prompt_tokens_details?.cached_tokens == ((0...12).contains(cached) ? cached : nil))
            precondition(sample.timings?.prompt_ms == nil && sample.timings?.decodeRate == 49)
        }
        var promptOnly = Completion.Stream()
        _ = try promptOnly.consume(#"data: {"choices":[],"timings":{"prompt_ms":125,"predicted_n":"n/a","predicted_per_second":49}}"#)
        precondition(promptOnly.timings?.prompt_ms == 125 && promptOnly.timings?.decodeRate == nil)
        mustFail { _ = try broken.consume("data:" + String(repeating: " ", count: 1024 * 1024)) }
        print("Stream: Unicode, delayed frames, reset, interrupted replies and usage passed")
    }

    private static func checkLoadedSessions() throws {
        var readings = InferenceGuard.GPUReadings()
        for value: Float? in [nil, .nan, .infinity, -1, 0, 125] { readings.record(value) }
        precondition(readings.sessionPeak == nil && readings.turnPeak == nil)
        readings.record(58)
        readings.beginTurn()
        precondition(readings.sessionPeak == 58 && readings.turnPeak == nil)
        readings.record(46)
        readings.record(51)
        readings.record(44)
        precondition(readings.sessionPeak == 58 && readings.turnPeak == 51)
        precondition(readings.recent() == 44 && readings.recent(at: .now.advanced(by: .seconds(6))) == nil)
        readings.record(nil)
        precondition(readings.recent() == nil && readings.sessionPeak == 58)
        let point = MonitorPoint(cpu: 0, gpu: 100, available: 2 * gib, temperature: 47.5)
        precondition(Page.system.matchesSettings("температура GPU") && Page.privacy.matchesSettings("история браузер"))
        precondition(Page.privacy.matchesSettings("export chats") && !Page.preferences.matchesSettings("история"))
        precondition(Page.preferences.matchesSettings("внешний вид") && Page.preferences.matchesSettings("dark theme"))
        precondition(Page.status.matchesSettings("кэш") && !Page.logs.matchesSettings("GPU температура"))
        let sampleChat = [
            Message(role: "assistant", content: "a", info: AnswerInfo(rate: 23, rateEstimated: false)),
            Message(role: "user", content: "b"),
            Message(role: "assistant", content: "c", info: AnswerInfo(rate: 42)),
            Message(role: "assistant", content: "d", info: AnswerInfo(rate: 31, rateEstimated: true))
        ]
        let observed = ReplySamples(sampleChat, measuredOnly: true)
        precondition(observed.rates == [23, nil, nil] && observed.latest == nil && !observed.includesEstimates)
        let combinedRates = ReplySamples(sampleChat, measuredOnly: false)
        precondition(combinedRates.rates == [23, 42, 31] && combinedRates.latest?.contains("≈") == true)
        precondition(ReplySamples(Array(repeating: sampleChat[0], count: 60), measuredOnly: true).rates.count == 45)
        precondition(point.cpu == 0 && point.gpu == 100 && point.available == 2 && point.temperature == 47.5)
        let missing = MonitorPoint(cpu: .nan, gpu: 101, available: -1, temperature: 0)
        precondition(missing.cpu == nil && missing.gpu == nil && missing.available == nil && missing.temperature == nil)
        let idlePool = Data(#"{"status":"healthy","engine_pool":{"loaded_count":0}}"#.utf8)
        precondition(Mirai.DesktopState.read(status: 200, data: idlePool) == .idle)
        precondition(Mirai.DesktopState.read(status: 503, data: idlePool) == .unknown)
        precondition(Mirai.DesktopState.read(status: 503, data: Data(#"{"status":"loading"}"#.utf8)) == .occupied)
        precondition(Mirai.DesktopState.read(status: 200, data: Data(#"{"status":"healthy","engine_pool":{"loaded_count":1}}"#.utf8)) == .occupied)
        for invalid in ["", "{}", #"{"status":"healthy","engine_pool":{"loaded_count":false}}"#,
                        #"{"status":"healthy","engine_pool":{"loaded_count":-1}}"#] {
            precondition(Mirai.DesktopState.read(status: 200, data: Data(invalid.utf8)) == .unknown)
        }
        for delta: Int64 in [-1, 0, 1] {
            let plan = Mirai.launchPlan(model: Mirai.standard, free: 22 * gib + delta)
            precondition(plan.status == (delta < 0 ? "BLOCKED" : "PREFLIGHT_OK"))
            precondition(plan.memory_estimate?.scenarios.first?.context == 131072)
            let extended = Mirai.launchPlan(model: Mirai.standard, free: 22 * gib + delta, window: .extended)
            precondition(extended.status == plan.status && extended.memory_estimate?.scenarios.first?.context == 262144)
        }
        for (mode, expected) in [(SmartSelect.Mode.auto, "auto"), (.eco, "quiet"), (.balance, "balanced"), (.performance, "max")] {
            let args = Mirai.arguments(folder: URL(fileURLWithPath: "/fixture"), mode: mode)
            precondition(args[args.firstIndex(of: "--q4-lab")! + 1] == expected)
            let extended = Mirai.arguments(folder: URL(fileURLWithPath: "/fixture"), mode: mode, window: .extended)
            precondition(extended == args + ["--desktop-context", "262144"])
            precondition(extended.contains("--desktop-session") && extended.contains("--zun-session-key"))
        }
        for page: Int64 in [4096, 16384] {
            var stats = vm_statistics64_data_t()
            stats.free_count = 5
            stats.speculative_count = 2
            stats.inactive_count = 8
            stats.external_page_count = 4
            precondition(availableRAM(stats, physical: 32 * page, pageSize: page) == 7 * page)
            stats.external_page_count = 15
            precondition(availableRAM(stats, physical: 32 * page, pageSize: page) == 13 * page)
            precondition(availableRAM(stats, physical: 12 * page, pageSize: page) == 0)
            stats.external_page_count = 0
            precondition(availableRAM(stats, physical: 32 * page, pageSize: page) == 3 * page)
            stats.speculative_count = 6
            precondition(availableRAM(stats, physical: 32 * page, pageSize: page) == 0)
        }
        var sample = InferenceGuard.ThermalSample()
        for value: Float? in [nil, .nan, .infinity, -1, 0, 125] { sample.record(value) }
        precondition((try? sample.hottest(adaptive: true)) == nil)
        sample.record(47)
        sample.record(82)
        sample.record(40)
        let hot = try sample.hottest(adaptive: true)
        var window = InferenceGuard.IdleWindow()
        do { _ = try window.record(hot, used: 0); fatalError("ignored partial hot reading") }
        catch InferenceGuard.Failure.temperature {}
        do { _ = try sample.hottest(adaptive: false); fatalError("strict guard accepted missing key") }
        catch InferenceGuard.Failure.sensors {}
        var fresh = InferenceGuard.ThermalSample()
        fresh.record(48)
        precondition((try? fresh.hottest(adaptive: false)) == 48)
        let search = ModelSearch.verified("qwen", ggufOnly: false)
        precondition(search.count == 7 && ModelSearch.verified("qwen4", ggufOnly: true).isEmpty)
        let item = SmartSelect.candidates[2]
        let link = "https://huggingface.co/\(item.repo)/blob/"
        precondition(ModelSearch.verified(link + item.revision + "/" + item.path, ggufOnly: true).count == 1)
        for invalid in [link + "main/other.gguf", link + String(repeating: "a", count: 40) + "/" + item.path,
                        "https://huggingface.co/unverified/Qwen3-4B-GGUF"] {
            precondition(ModelSearch.verified(invalid, ggufOnly: false).isEmpty)
        }
        let policy = AdaptiveMemory()
        let gate = InferenceGuard.MemoryGate(adaptive: {
            try policy.check(pressure: $0, available: gib, thermal: .fair)
        })
        try gate.observe(used: 373 << 20, pressure: 1)
        try gate.observe(used: 2 << 30, pressure: 1)
        precondition(gate.cooldownBaseline == 0)
        do { try gate.observe(used: 0, pressure: 2); fatalError("loaded under warning") }
        catch InferenceGuard.Failure.pressure {}
        policy.resident = true
        try gate.observe(used: 2 << 30, pressure: 2)
        for pressure: Int32 in [0, 3, 4] {
            do { try gate.observe(used: 0, pressure: pressure); fatalError("unsafe pressure") }
            catch InferenceGuard.Failure.pressure {}
        }
        do { try policy.check(pressure: 1, available: gib - 1, thermal: .nominal); fatalError("low RAM") }
        catch InferenceGuard.Failure.reserve {}
        do { try policy.check(pressure: 1, available: nil, thermal: .nominal); fatalError("missing telemetry") }
        catch InferenceGuard.Failure.memory {}
        do { try policy.check(pressure: 1, available: gib, thermal: .serious); fatalError("overheating") }
        catch InferenceGuard.Failure.thermalState {}
        do { try InferenceGuard.MemoryGate().observe(used: 1, pressure: 1); fatalError("legacy swap") }
        catch InferenceGuard.Failure.swap {}
        for (total, reserveMiB) in [(8, 512), (16, 512), (24, 768), (36, 1024), (128, 1024)] {
            let physical = Int64(total) * gib
            let reserve = Int64(reserveMiB) << 20
            do {
                try TurnAdmission.check(available: reserve - 1, physical: physical)
                fatalError("accepted insufficient headroom")
            } catch let warning as ModelCLI.Failure {
                precondition(warning.localizedDescription.contains(text("1 MiB", "1 МиБ")))
            }
            try TurnAdmission.check(available: reserve, physical: physical)
            for invalid in [nil, -1, physical + 1] as [Int64?] {
                do {
                    try TurnAdmission.check(available: invalid, physical: physical)
                    fatalError("accepted invalid telemetry")
                } catch InferenceGuard.Failure.memory {}
            }
        }
        var health = GGUFHealth()
        precondition(health.shouldRetry(URLError(.timedOut)))
        precondition(health.shouldRetry(URLError(.networkConnectionLost)))
        health.recovered()
        precondition(health.shouldRetry(URLError(.cannotConnectToHost)))
        precondition(health.shouldRetry(URLError(.timedOut)))
        precondition(!health.shouldRetry(URLError(.timedOut)))
        health.recovered()
        precondition(!health.shouldRetry(URLError(.badServerResponse)))
        precondition(!health.shouldRetry(URLError(.cancelled)))
        precondition(!health.shouldRetry(InferenceGuard.Failure.pressure))
        precondition(!health.shouldRetry(InferenceGuard.Failure.swapGrowth))
        precondition(!health.shouldRetry(InferenceGuard.Failure.sensors))
        print("Loaded sessions: headroom, invalid telemetry and bounded health retries passed")
    }

    @MainActor static func checkProjectRestart(_ phase: String, in root: URL) throws {
        let library = root.appendingPathComponent("Projects/library.json")
        let documentURL = root.appendingPathComponent("source.md")
        let savedURL = root.appendingPathComponent("edited.md")
        let source = "Cafe\u{301}\r\nПроект 🌿"
        let revised = source + "\n\nДополнение"
        let document = LocalDocument()
        let chat = Runtime()
        if phase == "write" {
            let project = LocalProject(title: "Fixture", notes: [.init(name: "source.md", content: source)])
            try LocalProject.save([project], to: library)
            let good = try Data(contentsOf: library)
            let truncated = Data(good.dropLast())
            try ChatStorage.writePrivate(truncated, to: library)
            var edit = ProjectNoteEdit(project: project.id, original: project.notes[0])
            edit.content = revised
            do {
                _ = try edit.save(to: library)
                fatalError("overwrote a truncated library")
            } catch is DecodingError {}
            let after = try Data(contentsOf: library)
            precondition(after == truncated && edit.changed && edit.content == revised)
            // Restore the fixture explicitly; the app must not silently reset the library.
            try ChatStorage.writePrivate(good, to: library)
            _ = try edit.save(to: library)

            try Data(source.utf8).write(to: documentURL)
            try document.load(documentURL)
            document.append("Дополнение")
            let revision = document.revision
            do {
                try document.export(to: root)
                fatalError("saved a document over its folder")
            } catch is CocoaError {}
            precondition(document.changed && document.revision == revision && document.content == revised)
            try document.export(to: savedURL)
            precondition(!document.changed)

            chat.messages = [Message(role: "user", content: "Question"),
                             Message(role: "assistant", content: "Answer")]
            precondition(chat.linkActiveChat(first: chat.messages[0].id, from: nil, to: project.id))
            chat.draft = "Unsent fixture"
            precondition(chat.insertExcerpt(revised) && chat.hasUnfinishedChat)
            let draft = chat.draft
            precondition(!chat.insertExcerpt(String(repeating: "x", count: DocumentExcerpts.draftLimit + 1)))
            precondition(chat.draft == draft && chat.importedText)
            try ChatStorage.save(chat.exportable, in: root)
            return
        }
        precondition(phase == "read")
        let projects = try LocalProject.read(library)
        let records = try ChatStorage.load(in: root)
        precondition(projects.count == 1 && projects[0].notes.count == 1)
        precondition(records.count == 1 && records[0].projectID == projects[0].id)
        precondition(records[0].messages.map(\.content) == ["Question", "Answer"])
        chat.history = records
        chat.resumeChat(records[0])
        precondition(chat.activeProject == projects[0].id && chat.draft.isEmpty && !chat.importedText)
        try document.load(savedURL)
        precondition(!document.changed && document.content.utf8.elementsEqual(revised.utf8))
        precondition(projects[0].notes[0].content.utf8.elementsEqual(revised.utf8))
        let original = try Data(contentsOf: documentURL)
        precondition(original == Data(source.utf8))
        print("Fresh process: project link, note retry, exact document bytes and draft isolation passed")
    }

    static func checkSensorDeadline() async throws {
        actor Cooling {
            var reads = 0
            func sample() -> Bool {
                reads += 1
                return reads == 2
            }
        }
        let coolingDown = Cooling()
        try await ServerGuard.waitForCooling { await coolingDown.sample() }
        let reads = await coolingDown.reads
        precondition(reads == 2)
        let stillHot = Cooling()
        do {
            try await ServerGuard.waitForCooling(until: .now + .milliseconds(100)) {
                await stillHot.sample()
            }
            fatalError("Retried after cooldown deadline")
        } catch InferenceGuard.Failure.cooldown {}
        let attempts = await stillHot.reads
        precondition(attempts == 1)
        try await ServerGuard.waitForCooling { true }
        do {
            try await ServerGuard.waitForCooling(until: .now) { fatalError("Read after cooldown deadline") }
            fatalError("Expired cooldown accepted")
        } catch InferenceGuard.Failure.cooldown {}
        do {
            try await ServerGuard.waitForCooling(until: .now + .milliseconds(100)) {
                try await Task.sleep(for: .seconds(3))
                return true
            }
            fatalError("Late cold sample accepted")
        } catch InferenceGuard.Failure.cooldown {}
        do {
            try await ServerGuard.waitForCooling { throw InferenceGuard.Failure.sensors }
            fatalError("Lost sensor failure")
        } catch InferenceGuard.Failure.sensors {}
        let cooling = Task { try await ServerGuard.waitForCooling { false } }
        cooling.cancel()
        do { try await cooling.value; fatalError("Ignored cooldown cancellation") }
        catch is CancellationError {}
        print("Server cooldown: retry, budget, timely, expired, slow, unavailable and cancelled samples passed")
        let value = try await ServerGuard.boundedRead { 47 }
        precondition(value == 47)
        do {
            let _: Int = try await ServerGuard.boundedRead { throw InferenceGuard.Failure.pressure }
            fatalError("Lost pressure failure")
        } catch InferenceGuard.Failure.pressure {}

        for cancel in [false, true] {
            // Simulate a system read that ignores cancellation until explicitly released.
            let (started, signal) = AsyncStream<CheckedContinuation<Int, Never>>.makeStream()
            let request = Task {
                try await ServerGuard.boundedRead(timeout: cancel ? .seconds(2) : .milliseconds(100)) {
                    await withCheckedContinuation { pending in
                        signal.yield(pending)
                        signal.finish()
                    }
                }
            }
            var iterator = started.makeAsyncIterator()
            guard let pending = await iterator.next() else { fatalError("Missing read") }
            let fallback = Task {
                try await Task.sleep(for: .seconds(3))
                fatalError("Sensor wait did not return")
            }
            defer { fallback.cancel(); pending.resume(returning: 50) }
            if cancel { request.cancel() }
            do { _ = try await request.value; fatalError("Accepted stalled sensor") }
            catch is CancellationError where cancel {}
            catch InferenceGuard.Failure.sensors where !cancel {}
        }
        print("Server sensor: sample, pressure, timeout and cancellation passed")
    }

    @MainActor static func checkServerDeadline() async throws {
        var expired = 0, admissions = 0
        let late = Runtime.ServerStartup(until: .now) { expired += 1 }
        let accepted = await late.admit { admissions += 1 }
        precondition(!accepted && !late.canContinue() && expired == 1 && admissions == 0)

        // Hold the main actor past the deadline so the timer cannot win the race.
        func blockAdmission() { Thread.sleep(forTimeInterval: 0.15) }
        let delayed = Runtime.ServerStartup(until: .now + .milliseconds(100)) { expired += 1 }
        let loaded = await delayed.admit { admissions += 1; blockAdmission() }
        precondition(!loaded && expired == 2 && admissions == 1)

        let deadline = ContinuousClock.now + .milliseconds(250)
        let silent = Runtime.ServerStartup(until: deadline) { expired += 1 }
        let stopped = Runtime.ServerStartup(until: deadline) { preconditionFailure("Stopped server expired") }
        stopped.cancel()
        let ready = Runtime.ServerStartup(until: deadline) { preconditionFailure("Ready server expired") }
        let timely = await ready.admit { admissions += 1 }
        precondition(timely && admissions == 2)
        let limit = deadline + .seconds(3)
        while expired < 3 && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        precondition(expired == 3 && !silent.canContinue() && !stopped.canContinue() && ready.canContinue())
        print("Server: silent, late, delayed admission, cancellation and continued monitoring passed")
    }

    @MainActor static func checkMLXDeadline() async throws {
        func delayAdmission() { Thread.sleep(forTimeInterval: 0.55) }
        for mode in ["silent", "partial", "late", "ready"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", "-I", "-u", "-c", #"""
                import sys, time
                mode = sys.argv[1]
                print('{"ready":true}')  # Test harness is running.
                if mode == "partial":
                    sys.stdout.write('{"ready":true')
                elif mode != "silent":
                    print('{"ready":true}')
                time.sleep(5)
                """#, mode]
            let channel = MLXChat()
            channel.attach(process)
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            // Exclude Python startup from the deliberately short test deadline.
            try await channel.waitReady()
            let deadline = ContinuousClock.now + (mode == "ready" ? .seconds(4) : .milliseconds(500))
            var expirations = 0, admitted = false
            let loaded = try await channel.confirmReady(until: deadline, markResident: {
                admitted = true
                if mode == "late" { delayAdmission() }
            }) {
                expirations += 1
                if process.isRunning { process.terminate() }
            }
            precondition(loaded == (mode == "ready") && expirations == (loaded ? 0 : 1))
            precondition(admitted == (mode == "ready" || mode == "late"))
        }
        print("MLX: silent, partial, delayed admission and timely handshake passed")
    }

    @MainActor static func checkDirectorySwitch() async throws {
        struct Listing: ModelListing {
            let folder: URL
            let scan: @Sendable () async throws -> [ModelFolder]
            func root() async throws -> URL { folder }
            func list() async throws -> [ModelFolder] { try await scan() }
        }
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = root.appendingPathComponent("old")
        let next = root.appendingPathComponent("next")
        try fs.createDirectory(at: old, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root) }
        let runtime = Runtime()
        runtime.draft = "Сохранить вопрос"
        let catalog = Catalog()
        catalog.chatRuntime = runtime
        catalog.useWorkspaceFixture(server: true, fixtureRoot: old)
        let selection = catalog.selectionID
        let name = catalog.selection!
        @MainActor func preserved() {
            precondition(catalog.root == old && catalog.selectionID == selection && catalog.serverMode)
            precondition(catalog.selection == name && catalog.current?.name == name)
            precondition(runtime.draft == "Сохранить вопрос" && runtime.child == nil)
        }
        let missing = Listing(folder: next) { fatalError("Tried listing a missing folder") }
        let clean = Catalog()
        await clean.refresh(using: missing, explicit: false)?.value
        precondition(clean.message == nil && clean.root == next && !fs.fileExists(atPath: next.path))
        let failed = catalog.refresh(using: missing, explicit: true)
        preserved()
        await failed?.value
        preserved()
        precondition(catalog.message != nil)
        try fs.createDirectory(at: next, withIntermediateDirectories: false)
        await catalog.refresh(using: Listing(folder: next) { throw POSIXError(.EACCES) }, explicit: true)?.value
        preserved()
        precondition(catalog.message != nil && !catalog.busy)
        await catalog.refresh(using: Listing(folder: next) {
            try FileManager.default.removeItem(at: next)
            return []
        }, explicit: true)?.value
        preserved()
        precondition(catalog.message != nil && !catalog.busy)
        try fs.createDirectory(at: next, withIntermediateDirectories: false)

        let moved = root.appendingPathComponent("moved")
        await catalog.refresh(using: Listing(folder: next) {
            try FileManager.default.moveItem(at: next, to: moved)
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: false)
            return [ModelFolder(name: "stale", missing: [], mlx: false)]
        }, explicit: true)?.value
        preserved()
        precondition(catalog.message != nil && !catalog.busy)
        let link = root.appendingPathComponent("link")
        try fs.createSymbolicLink(at: link, withDestinationURL: moved)
        await catalog.refresh(using: Listing(folder: link) {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: next)
            return []
        }, explicit: true)?.value
        preserved()
        precondition(catalog.message != nil && !catalog.busy)

        let gate = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let stale = catalog.refresh(using: Listing(folder: old) {
            started.continuation.finish()
            for await _ in gate.stream {}
            return []
        }, explicit: true)
        for await _ in started.stream {}
        preserved()
        await catalog.refresh(using: Listing(folder: next) {
            [ModelFolder(name: name, missing: [], mlx: false)]
        }, explicit: true)?.value
        gate.continuation.finish()
        await stale?.value
        precondition(catalog.root == next && catalog.selectionID != selection && catalog.selection == nil)
        precondition(catalog.models.map(\.name) == [name] && !catalog.serverMode)
        precondition(runtime.draft == "Сохранить вопрос" && runtime.child == nil)
        print("Catalog directory: missing default, failed switch, replacement, redirected link, stale scan and same-name retry passed")
    }

    static func checkCatalogReports() async throws {
        try await checkDirectorySwitch()
        func command(_ script: String) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script]
            return p
        }
        func list(_ p: Process) async throws -> [ModelFolder] {
            try await ModelCLI.report(p, limit: 32768, timeout: .seconds(5))
        }
        let error = command(#"echo '{"error":"invalid index"}' >&2; exit 1"#)
        do { _ = try await list(error); fatalError("Lost catalog error") }
        catch let failure as ModelCLI.Failure { precondition(failure.error == "invalid index") }
        let large = command("printf '%32768s' ''; printf x >&2; exec /bin/sleep 15")
        do { _ = try await list(large); fatalError("Accepted excess stderr") }
        catch let error as URLError where error.code == .dataLengthExceedsMaximum {}
        precondition(!large.isRunning)
        let stalled = command("exec /bin/sleep 15")
        let task = Task { try await list(stalled) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !stalled.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(stalled.isRunning)
        task.cancel()
        do { _ = try await task.value; fatalError("Ignored catalog cancellation") }
        catch is CancellationError {}
        precondition(!stalled.isRunning)
        // Simulate Foundation retaining stale running state after the child exited.
        let start = ContinuousClock.now
        let cleanup = Task {
            await DiagnosticReport.awaitStop(until: start + .milliseconds(50)) { true }
        }
        cleanup.cancel()
        await cleanup.value
        precondition(ContinuousClock.now >= start + .milliseconds(50) && ContinuousClock.now < start + .seconds(3))
        for script in ["printf xx", "printf xx; exec /bin/sleep 15"] {
            for _ in 0..<8 {
                let short = command(script)
                do {
                    _ = try await DiagnosticReport.run(short, limit: 1, timeout: .seconds(3))
                    fatalError("Oversized short report accepted")
                } catch let error as URLError where error.code == .dataLengthExceedsMaximum {}
                precondition(!short.isRunning)
            }
        }
        print("Diagnostic cleanup: stale state, cancellation and 16 short reports passed")
        let rows = try await list(command(#"printf '%-32768s' '[{"name":"fixture","missing":[],"mlx":true}]'"#))
        precondition(rows.count == 1 && rows[0].name == "fixture" && rows[0].mlx == true)
        print("Catalog reports: stderr, combined overflow, cancellation and multi-chunk retry passed")
    }

    static func checkMetalReports() async throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let helper = root.appendingPathComponent("fixture")
        let target = MetalProfile.cool
        let script = """
        #!/bin/sh
        case "$*" in
          "status 42") echo '{"state":"ready","supervisor_pid":42}' ;;
          "status") /usr/bin/head -c 65537 /dev/zero; exec /bin/sleep 15 ;;
          "start qwen4 --cool --context-32k --dry-run")
            test -d "$ZUN_MODELS" || exit 3
            echo 'ZUN cool | \(target.model) | 127.0.0.1:8003'
            echo '{"model":"\(target.model)","status":"BLOCKED","problems":[],"memory_estimate":{"estimated_available_gib":10,"scenarios":[{"context":32768,"budget_gib":12,"margin_gib":-2}]}}'
            exit 1 ;;
          *) exit 2 ;;
        esac
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        do {
            _ = try await Runtime.readStatus(helper)
            fatalError("Oversized status accepted")
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {}
        let status = try await Runtime.readStatus(helper, supervisor: 42)
        precondition(status.state == "ready" && status.supervisor_pid == 42)
        do {
            _ = try await Runtime.preflight(helper, root: root, target: target)
            fatalError("Low-memory plan accepted")
        } catch let error as ModelCLI.Failure {
            precondition(error.localizedDescription.contains("32K"))
        }
        print("Metal reports: oversized status, supervised retry and memory refusal passed")
    }

    @MainActor static func checkMLXCompatibility() throws {
        let version = UInt32(26 << 16 | 2 << 8 | 1)
        let commands: [UInt32] = [UInt32(LC_UUID), 24, 0, 0, 0, 0,
                                  UInt32(LC_BUILD_VERSION), 24, UInt32(PLATFORM_MACOS), version, 0, 0]
        func read(_ words: [UInt32]) -> UInt32? {
            words.withUnsafeBytes { MLXCompatibility.minimumVersion($0, count: 2) }
        }
        precondition(read(commands) == version)
        precondition(read(Array(commands.dropLast())) == nil)
        var damaged = commands
        damaged[1] = UInt32.max
        precondition(read(damaged) == nil)
        damaged = commands
        damaged[8] = UInt32(PLATFORM_IOS)
        precondition(read(damaged) == nil)
        do {
            try MLXCompatibility.require(version, system: .init(majorVersion: 26, minorVersion: 2, patchVersion: 0))
            fatalError("MLX patch requirement ignored")
        } catch { precondition(error.localizedDescription.contains("26.2.1")) }
        try MLXCompatibility.require(version, system: .init(majorVersion: 26, minorVersion: 2, patchVersion: 1))
        try MLXCompatibility.require(14 << 16, system: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0))

        // Use the test executable's own Mach-O commands; no oMLX or model is required.
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: root.appendingPathComponent("lib"), withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root) }
        for path in ["core.so", "lib/libmlx.dylib"] {
            try fs.createSymbolicLink(at: root.appendingPathComponent(path), withDestinationURL: Bundle.main.executableURL!)
        }
        let chat = Runtime()
        chat.draft = "Сохранить вопрос"
        precondition(!chat.checkMLXCompatibility(package: root, system: .init(majorVersion: 13, minorVersion: 9, patchVersion: 9)))
        precondition(chat.problem.contains("macOS") && chat.draft == "Сохранить вопрос" && chat.child == nil)
        precondition(chat.checkMLXCompatibility(package: root))
        try Data("broken".utf8).write(to: root.appendingPathComponent("lib/libjaccl.dylib"))
        precondition(!chat.checkMLXCompatibility(package: root) && chat.draft == "Сохранить вопрос")
        print("MLX macOS minimum: version boundary, alternate package, damaged commands and draft passed")
    }

    @MainActor static func checkMLXReport() async throws {
        try checkMLXCompatibility()
        let channel = MLXChat()
        func worker(_ body: String) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", body]
            return p
        }
        let exact = #"printf '%-1024s' '{"checked":true,"inference":false,"template":"runtime"}'"#
        let overflow = worker(exact + "; printf ' '; exec /bin/sleep 15")
        do {
            _ = try await channel.check(overflow, timeout: .seconds(5))
            fatalError("Oversized MLX report accepted")
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {}
        precondition(!overflow.isRunning)
        let stalled = worker(exact + "; exec 1>&-; exec /bin/sleep 15")
        do {
            _ = try await channel.check(stalled, timeout: .milliseconds(300))
            fatalError("Accepted report before worker exit")
        } catch let error as URLError where error.code == .timedOut {}
        precondition(!stalled.isRunning)
        let silent = worker("exec /bin/sleep 15")
        let request = Task { try await channel.check(silent, timeout: .seconds(5)) }
        let limit = ContinuousClock.now + .seconds(3)
        while !silent.isRunning && ContinuousClock.now < limit { await Task.yield() }
        precondition(silent.isRunning)
        request.cancel()
        do { _ = try await request.value; fatalError("Ignored MLX check cancellation") }
        catch is CancellationError {}
        precondition(!silent.isRunning)
        let report = try await channel.check(worker(exact))
        precondition(!report.isEmpty)
        print("MLX report: 1025 bytes, stalled exit, cancellation and 1024-byte retry passed")
    }

    @MainActor static func checkLocalStop() async throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        defer { if other.isRunning { other.terminate() } }
        let runtime = Runtime()
        runtime.draft = "Черновик"
        func wait(_ phase: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "Local stop timed out: \(phase), state=\(runtime.status.state)")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        for mode in ["ignore", "invalid", "eof", "normal"] {
            let marker = root.appendingPathComponent(mode)
            let chat = LocalChat(root: root, model: "fixture", checking: false, stableSwap: false,
                                 limit: 8, thinking: false, instruction: "", lora: nil, paired: false)
            let p = chat.process
            // Signal readiness after installing the disposition. exec preserves
            // ignored signals and keeps the fixture in the same process.
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", #"""
                if [ "$1" != normal ]; then trap '' TERM; fi
                : > "$2"
                case "$1" in
                    invalid) printf '%s\n' '{"error":"fixture failure"}' ;;
                    eof) exec 1>&- 2>&- ;;
                esac
                exec /bin/sleep 20
                """#, "fixture", mode, marker.path]
            defer { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
            runtime.problem = ""
            try runtime.startLocalFixture(chat)
            try await wait("\(mode) startup") { !p.isRunning || fs.fileExists(atPath: marker.path) }
            precondition(p.isRunning, "Local fixture exited during \(mode) startup: \(p.terminationStatus)")
            if mode == "invalid" || mode == "eof" {
                try await wait("\(mode) reader") { runtime.status.state == "stopping" }
            } else {
                runtime.stop()
            }
            if mode != "normal" {
                runtime.stop()
                try await Task.sleep(for: .milliseconds(100))
                precondition(p.isRunning && runtime.child === p && runtime.local === chat)
                precondition(runtime.status.state == "stopping" && !runtime.canChatLocally(Catalog()))
            }
            try await wait("\(mode) exit") { runtime.child == nil }
            precondition(!p.isRunning && runtime.local == nil && !runtime.asking && other.isRunning)
            precondition(p.terminationStatus == (mode == "normal" ? SIGTERM : SIGKILL))
            let expected = mode == "eof" ? URLError(.timedOut).localizedDescription : (mode == "invalid" ? "fixture failure" : "")
            precondition(runtime.problem == expected)
            precondition(runtime.draft == "Черновик" && runtime.status.state == "stopped")
        }
        print("Local CLI: stop, ignored termination, read failure, stalled EOF, draft and retry passed")
    }

    @MainActor static func checkLocalFrames() async throws {
        func read(_ script: String, receive: (LocalChat.Packet) -> Void) async throws {
            let chat = LocalChat(root: FileManager.default.temporaryDirectory, model: "fixture",
                                 checking: false, stableSwap: false, limit: 8, thinking: false,
                                 instruction: "", lora: nil, paired: false)
            chat.process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            chat.process.arguments = ["python3", "-I", "-u", "-c", script]
            try chat.process.run()
            defer { chat.stop() }
            try await chat.read { receive($0) }
        }
        var deltas = [String]()
        try await read(#"""
            print('{"delta":"А\u0085Б\u2028В\u2029Г🚀"}')
            print('{"delta":"повтор"}')
            print('{"delta":"' + 'x' * (262144 - len('{"delta":""}') - 1) + '"}')
            """#) { deltas.append($0.delta!) }
        precondition(deltas.count == 3 && deltas[0] == "А\u{85}Б\u{2028}В\u{2029}Г🚀" && deltas[1] == "повтор")
        precondition(deltas[2].utf8.count == 262144 - #"{"delta":""}"#.utf8.count - 1)
        do {
            try await read(#"print('{"answer":"partial"}', end='')"#) { _ in fatalError("Partial packet") }
            fatalError("Accepted EOF without LF")
        } catch let error as URLError where error.code == .networkConnectionLost {}
        do {
            try await read(#"print('{"delta":"' + 'x' * (262144 - len('{"delta":""}')) + '"}')"#) { _ in
                fatalError("Oversized packet")
            }
            fatalError("Accepted oversized local frame")
        } catch let error as URLError where error.code == .cannotDecodeContentData {}
        print("Local CLI: Unicode, follow-up, clean EOF, missing LF and byte limit passed")
    }

    @MainActor static func checkSearchPrivacy() async throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.currentDirectoryURL = root
        server.arguments = ["python3", "-I", "-u", "-c", #"""
            import http.server, json, os, pathlib, sys, time
            class Handler(http.server.BaseHTTPRequestHandler):
                def log_message(self, *args): pass
                def do_GET(self):
                    if self.path == '/health':
                        data = dict(service='zun-workspace', online=True, busy=False, ready=True)
                    else:
                        assert self.path == '/v1/models'
                        data = dict(data=[dict(id=model) for model in sys.argv[1:]])
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps(data).encode())
                def do_POST(self):
                    body = self.rfile.read(int(self.headers['Content-Length']))
                    if self.path == '/ui/drain':
                        owner = json.loads(body)['owner']
                        assert owner
                        previous = getattr(self.server, 'owner', None)
                        assert previous is None or previous == owner
                        self.server.owner = owner
                        self.send_response(409 if previous is None else 200)
                        self.end_headers()
                        return
                    with open('requests', 'a') as log:
                        print(json.dumps([self.path, json.loads(body)]), file=log)
                    self.send_response(502)
                    self.end_headers()
            server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
            pathlib.Path('port').write_text(str(server.server_port))
            server.timeout = 0.5
            deadline = time.monotonic() + 30
            while os.getppid() != 1 and time.monotonic() < deadline:
                server.handle_request()
            """#] + WorkspaceEngine.allCases.map(\.modelID)
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let workspace = WorkspaceChat.shared
        let original = workspace.endpoint
        defer { workspace.endpoint = original }
        let deadline = ContinuousClock.now + .seconds(15)
        func wait(_ ready: () -> Bool) async throws {
            while !ready() {
                precondition(server.isRunning && ContinuousClock.now < deadline, "Search fixture timed out")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let portFile = root.appendingPathComponent("port")
        try await wait { (try? String(contentsOf: portFile, encoding: .utf8)).flatMap(UInt16.init) != nil }
        let port = try String(contentsOf: portFile, encoding: .utf8)
        workspace.endpoint = URL(string: "http://127.0.0.1:\(port)")!
        let managed = WorkspaceChat()
        managed.endpoint = workspace.endpoint
        managed.attachServerFixture(server)
        do {
            try await managed.stopServer()
            fatalError("Accepted HTTP 409")
        } catch is WorkspaceChat.DrainRefused {}
        try await managed.stopServer()
        do {
            try await managed.stopServer()
            fatalError("Repeated acknowledged drain")
        } catch let error as URLError where error.code == .cannotConnectToHost {}
        precondition(managed.blocksRestart && server.isRunning)
        print("Workspace HTTP drain: 409, owner-preserving retry and duplicate rejection passed")
        let catalog = Catalog()
        catalog.optimized = true
        let chat = Runtime()
        chat.messages = [Message(role: "user", content: "private history today"),
                         Message(role: "assistant", content: "private answer")]
        chat.history = [ChatRecord(messages: [Message(role: "user", content: "private archive")])]
        func submit(_ expected: String, localOnly: Bool = false, line: UInt = #line) async throws {
            let draft = chat.draft
            chat.submitDraft(catalog, localOnly: localOnly)
            precondition(chat.asking && chat.lookupQuery == expected, "Unexpected search at \(line)")
            try await wait { !chat.asking }
            precondition(chat.draft == draft && !chat.problem.isEmpty && chat.lookupQuery.isEmpty)
        }
        chat.draft = "  погода сегодня  "
        try await submit("")
        chat.lookupMode = .once
        try await submit("погода сегодня")
        precondition(chat.lookupMode == .off)
        try await submit("")
        chat.lookupMode = .auto
        try await submit("", localOnly: true)
        precondition(chat.insertExcerpt("private document", canvas: UUID()))
        chat.lookupMode = .auto
        try await submit("")
        chat.removeExcerpt()
        chat.draft = ""
        chat.lookupMode = .once
        chat.revise(chat.messages[0], again: false, catalog: catalog)
        try await submit("")
        precondition(chat.importedText && chat.lookupMode == .off && chat.editing == nil)
        chat.lookupMode = .auto
        try await submit("")
        chat.draft = ""
        precondition(!chat.importedText)
        let log = try String(contentsOf: root.appendingPathComponent("requests"), encoding: .utf8)
        let rows = try log.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [Any] }
        precondition(rows.map { $0[0] as! String } == ["/ui/budget", "/ui/search", "/ui/budget",
                                                      "/ui/budget", "/ui/budget", "/ui/budget", "/ui/budget"])
        precondition(rows[1][1] as? [String: String] == ["query": "погода сегодня"])
        print("Search privacy: off, once, failure, retry, Quick, excerpt and history passed")
    }

    @MainActor static func checkWorkspaceDrain() async throws {
        let external = WorkspaceChat()
        do {
            try await external.drainServer { fatalError("Sent drain without owning a server") }
            fatalError("Accepted external server")
        } catch let error as URLError where error.code == .cannotConnectToHost {}

        for mode in ["success", "lost-reply", "busy", "late-exit", "acknowledged"] {
            let chat = WorkspaceChat()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            chat.attachServerFixture(process)
            precondition(chat.ownsServer && chat.blocksRestart && !chat.fixtureCanRecover)
            do {
                try await chat.drainServer { throw WorkspaceChat.DrainRefused() }
                fatalError("Ignored busy server")
            } catch is WorkspaceChat.DrainRefused {}
            precondition(chat.ownsServer && process.isRunning)

            @MainActor func exitFixture() async throws {
                process.terminate()
                let deadline = ContinuousClock.now + .seconds(5)
                while process.isRunning {
                    precondition(ContinuousClock.now < deadline, "Drain fixture failed to exit")
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            if mode == "busy" {
                try await exitFixture()
                precondition(chat.fixtureCanRecover && !chat.blocksRestart)
                continue
            }
            if mode == "late-exit" || mode == "acknowledged" {
                do {
                    try await chat.drainServer {
                        if mode == "late-exit" { throw URLError(.networkConnectionLost) }
                    }
                    precondition(mode == "acknowledged")
                } catch let error as URLError where error.code == .networkConnectionLost {
                    precondition(mode == "late-exit")
                }
                precondition(chat.blocksRestart && chat.ownsServer)
                try await exitFixture()
                precondition(!chat.blocksRestart && !chat.fixtureCanRecover)
                continue
            }
            do {
                try await chat.drainServer {
                    do {
                        try await chat.drainServer { fatalError("Sent duplicate drain") }
                        fatalError("Accepted duplicate drain")
                    } catch let error as URLError where error.code == .cannotConnectToHost {}
                    try await exitFixture()
                    precondition(!chat.ownsServer && chat.blocksRestart && !chat.fixtureCanRecover)
                    chat.recoverExitedServer()
                    if mode == "lost-reply" { throw URLError(.networkConnectionLost) }
                }
                precondition(mode == "success")
            } catch let error as URLError where error.code == .networkConnectionLost {
                precondition(mode == "lost-reply")
            }
            precondition(!chat.blocksRestart && !chat.fixtureCanRecover)
        }
        print("Workspace drain: ownership, busy retry, duplicate, early exit and lost reply passed")
    }

    @MainActor static func checkServerDiagnostics() async throws {
        let missing = Process()
        missing.executableURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try ServerDiagnostics.launch(missing, errors: Pipe()) { _, _ in fatalError("Exit for failed launch") }
            fatalError("Launched missing executable")
        } catch { precondition(missing.terminationHandler == nil) }

        for mode in ["held", "early", "normal"] {
            let process = Process()
            let errors = Pipe(), input = Pipe()
            let extra = mode == "held" ? dup(errors.fileHandleForWriting.fileDescriptor) : -1
            if mode == "held" { precondition(extra >= 0) }
            defer {
                if extra >= 0 { close(extra) }
                if process.isRunning { process.terminate() }
            }
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: marker) }
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.standardInput = input
            process.arguments = ["-c", #"""
                printf '%1048576s' '' >&2
                printf 'Address already in use' >&2
                if [ "$1" = early ]; then
                    exec 2>&-
                    : > "$2"
                    read line
                fi
                exit 7
                """#, "fixture", mode, marker.path]
            var result: String?
            try ServerDiagnostics.launch(process, errors: errors) { finished, detail in
                precondition(finished === process && !finished.isRunning && finished.terminationStatus == 7)
                precondition(result == nil)
                result = detail
            }
            let deadline = ContinuousClock.now + .seconds(8)
            if mode == "early" {
                while !FileManager.default.fileExists(atPath: marker.path) {
                    precondition(ContinuousClock.now < deadline, "Server stderr blocked")
                    try await Task.sleep(for: .milliseconds(10))
                }
                precondition(result == nil && process.isRunning)
                try input.fileHandleForWriting.close()
            }
            while result == nil {
                precondition(ContinuousClock.now < deadline, "Server exit delayed: \(mode)")
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(result?.utf8.count == 8192 && result?.hasSuffix("Address already in use") == true)
        }
        print("Server diagnostics: launch failure, held writer, early EOF, 8 KiB tail and retry passed")
    }

    @MainActor static func checkPipeFraming() async throws {
        try await checkWorkspaceDrain()
        try await checkServerDiagnostics()
        try await checkLocalStop()
        try await checkSearchPrivacy()
        try await checkLocalFrames()
        try await checkCatalogReports()
        try await checkMetalReports()
        try await checkMLXReport()
        try await checkServerDeadline()
        try await checkMLXDeadline()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-u", "-c", #"""
            import json, runpy, sys
            emit = runpy.run_path("apps/zun-mac/mlx_worker.py")["emit"]
            emit(ready=True)
            for limit in (1024, 8):
                request = json.loads(input())
                assert request["max_tokens"] == limit
                emit(delta=request["messages"][0]["content"])
                emit(prompt_tokens=4096-limit, completion_tokens=1)
            input()
            sys.stdout.write('{"prompt_tokens":5,"completion_tokens":1}')
            """#]
        let channel = MLXChat()
        channel.attach(process)
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try await channel.waitReady()
        do {
            _ = try await channel.send([Message(role: "user", content: "too long")], limit: 1025) { _ in
                fatalError("MLX received invalid limit")
            }
            fatalError("Accepted invalid MLX limit")
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {}
        for (text, limit) in [("А\u{85}Б\u{2028}В\u{2029}Г\r\n🚀", 1024), ("повтор", 8)] {
            var answer = ""
            let usage = try await channel.send([Message(role: "user", content: text)], limit: limit) { answer += $0 }
            precondition(answer.utf8.elementsEqual(text.utf8) && usage.completion_tokens == 1)
        }
        do {
            _ = try await channel.send([Message(role: "user", content: "EOF")], limit: 8) { _ in
                fatalError("Unexpected content")
            }
            fatalError("Accepted unterminated final frame")
        } catch let error as URLError where error.code == .networkConnectionLost {}
        let large = Process()
        large.executableURL = process.executableURL
        large.arguments = ["python3", "-I", "-u", "-c", #"""
            for size in (262144, 262145):
                input()
                frame = '{"delta":""}'
                print('{"delta":"' + 'x' * (size - len(frame) - 1) + '"}')
                print('{"prompt_tokens":5,"completion_tokens":1}')
            """#]
        let bounded = MLXChat()
        bounded.attach(large)
        try large.run()
        defer { if large.isRunning { large.terminate() } }
        let request = [Message(role: "user", content: "boundary")]
        var received = 0
        _ = try await bounded.send(request, limit: 8) { received += $0.utf8.count }
        precondition(received == 256 * 1024 - #"{"delta":""}"#.utf8.count - 1)
        do {
            _ = try await bounded.send(request, limit: 8) { _ in fatalError("Oversized delta") }
            fatalError("Accepted oversized response")
        } catch let error as URLError where error.code == .cannotDecodeContentData {}
        print("MLX pipe: Unicode separators, follow-up, truncated final frame and size boundary passed")
    }

    @MainActor static func checkInvalidPipeReplies() async throws {
        let cases: [(String, String, Int)] = [
            (#"{"prompt_tokens":32760,"completion_tokens":1}"#, "", 0),
            (#"{"delta":"text"}"# + "\n" + #"{"prompt_tokens":3,"completion_tokens":0}"#, "text", 0),
            (#"{"prompt_tokens":3,"completion_tokens":0,"balance":{"first_token_s":0.2}}"#, "", 0),
            (#"{"prompt_tokens":3,"completion_tokens":-1}"#, "", 0),
            (#"{"error":"context","delta":"bad"}"#, "", 0),
            (#"{"sample":true,"delta":"bad"}"#, "", 0),
            (#"{"error":"unexpected","prompt_tokens":1,"completion_tokens":1}"#, "", 0),
            (#"{"delta":"bad","prompt_tokens":1,"completion_tokens":1}"#, "", 0),
            (#"{"ready":true,"delta":"bad"}"#, "", 0),
            (#"{"delta":"partial"}"# + "\n" + #"{"error":"context"}"#, "partial", 0),
            (#"{"sample":true}"# + "\n" + #"{"error":"context"}"#, "", 1)
        ]
        for (frames, expected, samples) in cases {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", "-I", "-c", """
                import sys
                input()
                print(sys.argv[1], flush=True)
                if sys.argv[1].startswith('{"sample":true}'):
                    input()
                print('{"prompt_tokens":1,"completion_tokens":1}', flush=True)
                """, frames]
            let channel = FermionSession(context: 32768)
            channel.attach(process)
            var reads = 0, answer = ""
            channel.sample = { reads += 1; return ["cpu": 55, "gpu": 50] }
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            do {
                _ = try await channel.send([Message(role: "user", content: "fixture")], limit: 8) { answer += $0 }
                fatalError("Accepted invalid reply")
            } catch let error as URLError where error.code == .cannotDecodeContentData {}
            precondition(answer == expected && reads == samples && channel.lastBalance == nil)
        }
        print("Pipe: mixed frames and late context refusals rejected")
    }

    @MainActor static func checkPipeCancellation() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-u", "-c", #"""
            import json, select, sys
            assert json.loads(input())["messages"][0]["content"] == "retry"
            print('{"sample":true}')
            if not select.select([sys.stdin], [], [], 3)[0]:
                sys.exit(2)
            if sys.stdin.readline():
                print('{"prompt_tokens":1,"completion_tokens":1}')
                sys.exit(3)
            """#]
        let channel = FermionSession(context: 4096)
        channel.attach(process)
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await channel.send([Message(role: "user", content: "cancelled")], limit: 8) { _ in
                fatalError("Output before retry")
            }
        }
        do { _ = try await cancelled.value; fatalError("Sent cancelled question") }
        catch is CancellationError {}

        var sampled = false
        channel.sample = {
            sampled = true
            // Return a valid reading despite cancellation, as a late sensor callback can.
            withUnsafeCurrentTask { $0?.cancel() }
            return ["cpu": 55, "gpu": 50]
        }
        let retry = Task { @MainActor in
            try await channel.send([Message(role: "user", content: "retry")], limit: 8) { _ in
                fatalError("Output after cancellation")
            }
        }
        do { _ = try await retry.value; fatalError("Used cancelled sensor result") }
        catch is CancellationError {}
        for _ in 0..<500 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        precondition(sampled && !process.isRunning && process.terminationStatus == 0)
        print("Fermion: cancelled question skipped, retry reached sensor, late sample replaced by EOF")
    }

    @MainActor static func checkFermionPipe() async throws {
        try await checkPipeCancellation()
        try await checkPipeFraming()
        try await checkInvalidPipeReplies()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "apps/zun-mac/tests/fermion_worker_test.py", "--pipe-fixture"]
        let channel = FermionSession(context: 32768)
        channel.attach(process)
        var samples = 0
        channel.sample = { samples += 1; return ["cpu": 55, "gpu": 50] }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try await channel.waitReady(backend: "metal", version: FermionSession.version, verifyContext: true)
        do {
            let oversized = Message(role: "user", content: String(repeating: "/", count: 256 * 1024))
            _ = try await channel.send([oversized], limit: 8) { _ in fatalError("Oversized frame sent") }
            fatalError("Missing wire limit")
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {}
        do {
            _ = try await channel.send([Message(role: "user", content: "x")], limit: 32767) { _ in
                fatalError("Fermion received impossible limit")
            }
            fatalError("Missing Fermion reserve")
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {}
        for size in [20659, 30720, 30719, 23] {
            var answer = ""
            let question = Message(role: "user", content: String(repeating: "x", count: size))
            do {
                let turns = size == 23 ? [Message(role: "user", content: "first"),
                                          Message(role: "assistant", content: "Привет!"), question] : [question]
                let usage = try await channel.send(turns, limit: 2048, effort: size == 23 ? "high" : "none") { answer += $0 }
                precondition(usage.completion_tokens == (size == 23 ? 4 : 2))
                precondition(usage.decodeRate != nil && usage.decodeRate == channel.lastBalance?["decode_tps"])
                guard let first = channel.lastBalance?["first_token_s"],
                      let visible = channel.lastBalance?["first_visible_s"] else { fatalError("Missing worker timings") }
                // The virtual clock advances for two hidden tokens on the follow-up.
                precondition(size == 23 ? visible > first : visible == first)
                precondition(size != 30720 && usage.prompt_tokens == size && answer == "Привет!")
                precondition(samples >= (size + 511) / 512 && channel.lastBalance?["gpu_peak_c"] == 50)
                var info = AnswerInfo(gpuPeak: 48)
                info.applyBalance(channel.lastBalance!)
                precondition(info.cpuPeak == 55 && info.gpuPeak == 50)
                precondition(info.coolingSeconds == 0 && (info.pacingSeconds ?? 0) > 0)
            } catch is ModelCLI.Failure {
                precondition(size == 30720 && answer.isEmpty && channel.lastBalance == nil && samples == 0)
            }
            samples = 0
        }
        try await checkFermionAPI(channel)
        print("Fermion Swift/Python: synthetic 20659 tokens, overflow and follow-up passed")
    }

    @MainActor static func checkFermionAPI(_ channel: FermionSession) async throws {
        var calls = 0
        let api = try FermionAPI(context: channel.context) { request, emit in
            if let prompt = request.messages.last?.content, ["blank", "indent"].contains(prompt) {
                emit("\n")
                emit(" \t")
                if prompt == "indent" { emit("return 1"); emit("\n") }
                return Completion.Usage(prompt_tokens: 1, completion_tokens: 4, prompt_tokens_details: nil)
            }
            calls += 1
            if request.messages.last?.content == "hold" {
                try await Task.sleep(for: .seconds(5))
            }
            return try await channel.send(request.messages, limit: request.limit, effort: request.effort, delta: emit)
        }
        defer { api.stop() }
        api.start { precondition($0) }
        for _ in 0..<300 where api.host.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(api.host.hasPrefix("127.0.0.1:"))
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 4
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        func query(_ body: String? = nil, key: String? = nil, origin: Bool = false,
                   expected: Int = 200) async throws -> String {
            let path = body == nil ? "models" : "chat/completions"
            var request = URLRequest(url: URL(string: "http://\(api.host)/v1/\(path)")!)
            request.setValue("Bearer " + (key ?? api.key), forHTTPHeaderField: "Authorization")
            if origin { request.setValue("https://example.invalid", forHTTPHeaderField: "Origin") }
            if let body {
                request.httpMethod = "POST"
                request.httpBody = Data(body.utf8)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await session.data(for: request)
            precondition((response as? HTTPURLResponse)?.statusCode == expected)
            return String(decoding: data, as: UTF8.self)
        }
        for streaming in [false, true] {
            let request = #"{"model":"neutrino-2","messages":[{"role":"user","content":"blank"}],"stream":\#(streaming)}"#
            let error = try await query(request, expected: 502)
            precondition(error.contains("Bad Gateway") && !error.contains("data:"))
            let reply = try await query(request.replacingOccurrences(of: "blank", with: "indent"))
            let records = streaming ? reply.components(separatedBy: "\n\n").compactMap {
                $0.hasPrefix("data: {") ? String($0.dropFirst(6)) : nil
            } : [reply]
            var content = ""
            for record in records {
                let json = try JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any]
                let choices = json?["choices"] as? [[String: Any]]
                let part = choices?.first?[streaming ? "delta" : "message"] as? [String: String]
                content += part?["content"] ?? ""
            }
            precondition(content == "\n \treturn 1\n")
            precondition(!streaming || reply.hasSuffix("data: [DONE]\n\n"))
        }
        let models = try await query()
        precondition(models.contains("neutrino-2") && models.contains("32768"))
        _ = try await query(key: "invalid", expected: 401)
        _ = try await query(origin: true, expected: 401)
        let body = #"{"model":"neutrino-2","messages":[{"role":"user","content":"hello"}],"stream":false}"#
        _ = try await query(body.replacingOccurrences(of: "\"stream\":false", with: "\"max_tokens\":32767"), expected: 400)
        _ = try await query(body.replacingOccurrences(of: "user", with: "system"), expected: 400)
        precondition(calls == 0)
        let json = try await query(body)
        precondition(json.contains("Привет!") && json.contains("total_tokens"))
        let sse = try await query(body.replacingOccurrences(of: "false", with: "true"))
        precondition(sse.contains("chat.completion.chunk") && sse.contains("Привет") && sse.hasSuffix("data: [DONE]\n\n"))
        let pending = Task { try await query(body.replacingOccurrences(of: "hello", with: "hold")) }
        for _ in 0..<100 where calls < 3 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(calls == 3)
        _ = try await query(body, expected: 409)
        pending.cancel()
        _ = try? await pending.value
        for _ in 0..<100 where api.hasTurn { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!api.hasTurn)
        let next = try await query(body)
        precondition(next.contains("Привет!") && calls == 4)
        // Fill the HTTP budget exactly. Escaping each slash would exceed the 256 KiB pipe limit.
        let padding = 192 * 1024 - body.utf8.count + "hello".utf8.count
        let large = body.replacingOccurrences(of: "hello", with: String(repeating: "/", count: padding))
        let result = try await query(large)
        precondition(result.contains("Привет!") && calls == 5)
        let response = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        let usage = response?["usage"] as? [String: Int]
        precondition(usage?["prompt_tokens"] == (padding + 15) / 16)
        let followUp = try await query(body)
        precondition(followUp.contains("Привет!") && calls == 6)
        for streaming in [false, true] {
            let request = body.replacingOccurrences(of: "false", with: String(streaming))
            let empty = try await query(request.replacingOccurrences(of: "hello", with: "zero-output"), expected: 502)
            precondition(empty.contains("Bad Gateway") && !empty.contains("data:") && channel.lastBalance == nil)
            let retry = try await query(request)
            precondition(retry.contains("Привет") && (!streaming || retry.hasSuffix("data: [DONE]\n\n")))
        }
        print("Fermion API: zero-token JSON and SSE returned 502 before content and allowed retry")
        print("Fermion API: authenticated loopback, JSON, SSE, busy, disconnect and reconnect passed")
    }

    @MainActor static func checkFermionLifecycle() async throws {
        let selection = Catalog()
        selection.useWorkspaceFixture(server: true, miraiFree: 26 * gib)
        let original = selection.selection
        let owner = Runtime()
        owner.draft = "unsent"
        let item = ModelImport(url: FileManager.default.temporaryDirectory, gguf: nil,
                               inspection: nil, format: "Neutrino-2", size: 6, neutrino: .absent)
        for optimized in [true, false] {
            selection.optimized = optimized
            let previous = selection.selectionID
            precondition(!owner.startFermion(item, catalog: selection, expected: previous))
            precondition(owner.child == nil && owner.draft == "unsent" && previous == selection.selectionID)
            precondition(selection.beginFermion(expected: UUID()) == nil)
            let active = selection.beginFermion(expected: previous)!
            precondition(!selection.optimized && selection.serverMode && selection.fermionSelected)
            precondition(!selection.mirai && owner.chatModelTitle(selection) == "Neutrino-2")
            precondition(selection.beginFermion(expected: active) == nil)
            selection.endFermion(previous)
            precondition(selection.selectionID == active)
            selection.endFermion(active)
            precondition(!selection.fermionSelected && selection.optimized == optimized && selection.selection == original)
            precondition(selection.mirai && selection.selectionID != previous && selection.selectionID != active)
        }
        print("Fermion catalog: unavailable helper, stale selection, exclusive session and restoration passed")
        typealias Window = FermionSession.Window
        func fit(_ free: Int64?, physical: UInt64 = 32 << 30, metal: UInt64 = 24 << 30,
                 draft: Bool = true) -> Window? {
            try? Window.fit(physical: physical, free: free, metal: metal, draft: draft)
        }
        let floor = Mirai.minimumAvailable
        precondition(fit(nil) == nil && fit(floor - 1) == nil && fit(floor) == .compact)
        precondition(fit(26 * gib, physical: 31 << 30) == nil && fit(26 * gib, metal: 0) == nil)
        for (extraMiB, window) in [(384, Window.medium), (1152, .large), (2560, .extended)] {
            let threshold = floor + (Int64(extraMiB) << 20)
            precondition(fit(threshold) == window && fit(threshold - 1) != window)
        }
        let budget = UInt64(Window.extended.workingSet(draft: false) / 85 + 1) * 100
        precondition(fit(26 * gib, metal: budget, draft: false) == .extended)
        precondition(fit(26 * gib, metal: budget) == .large)
        precondition(MLXChat().context == 4096)
        let runtime = Runtime()
        runtime.draft = "keep this draft"
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<500 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            fatalError("Fermion fixture timed out")
        }
        var revoked: String?
        let timeouts = ["silent", "partial", "late"]
        for mode in ["pending"] + timeouts + ["wrong", "mismatch", "stream", "api", "api-disconnect", "api", "blank", "zero", "ready", "admission", "rate"] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(mode)
            selection.optimized = true
            let channel = try runtime.startFermionFixture(folder, catalog: selection,
                loadTimeout: timeouts.contains(mode) ? .milliseconds(500) : .seconds(120)) {
                // Hold the main actor during the final check so the timer cannot run first.
                if mode == "late" { Thread.sleep(forTimeInterval: 0.55) }
                return true
            }
            precondition(!selection.optimized && selection.fermionSelected && runtime.chatModelTitle(selection) == "Neutrino-2")
            let process = runtime.child!
            precondition(!runtime.ready && runtime.status.port == nil)
            do { try runtime.startFermionFixture(folder); fatalError("second child accepted") }
            catch InklingSource.Failure.exists {}
            if mode == "api" || mode == "api-disconnect" {
                try await wait { runtime.ready }
                channel.sample = { ["cpu": 71, "gpu": 58] }
                precondition(runtime.fixtureAPIKey == nil)
                runtime.keepForClients()
                try await wait { runtime.servingClients }
                let key = runtime.fixtureAPIKey!
                precondition(key != revoked && runtime.clientEndpoint.hasPrefix("http://127.0.0.1:"))
                precondition(runtime.terminalExample?.contains(key) == false)
                var request = URLRequest(url: URL(string: runtime.clientEndpoint + "/chat/completions")!, timeoutInterval: 5)
                request.httpMethod = "POST"
                request.httpBody = Data(#"{"model":"neutrino-2","max_tokens":8,"messages":[{"role":"user","content":"fixture"}]}"#.utf8)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }
                if let revoked {
                    request.setValue("Bearer " + revoked, forHTTPHeaderField: "Authorization")
                    let (_, denied) = try await session.data(for: request)
                    precondition((denied as! HTTPURLResponse).statusCode == 401)
                }
                request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
                if mode == "api-disconnect" {
                    // This worker emits one delta and blocks until the client leaves.
                    request.httpBody = Data(#"{"model":"neutrino-2","stream":true,"max_tokens":8,"messages":[{"role":"user","content":"fixture"}]}"#.utf8)
                    let (bytes, response) = try await session.bytes(for: request)
                    precondition((response as! HTTPURLResponse).statusCode == 200)
                    precondition(response.mimeType == "text/event-stream")
                    var received = false
                    for try await line in bytes.lines where line.contains("Привет") {
                        precondition(runtime.ready && process.isRunning && runtime.fixtureAPIKey == key)
                        received = true
                        bytes.task.cancel()
                        break
                    }
                    precondition(received)
                    try await wait { runtime.child == nil }
                    precondition(!process.isRunning && !runtime.ready)
                    print("Fermion API: SSE disconnect after first content stopped the worker")
                } else {
                    // The two API sessions exercise JSON and SSE with the same
                    // request before and after the simulated memory recovery.
                    let streaming = revoked != nil
                    if streaming {
                        request.httpBody = Data(#"{"model":"neutrino-2","stream":true,"max_tokens":8,"messages":[{"role":"user","content":"fixture"}]}"#.utf8)
                    }
                    // Disconnect before the worker sees a question. Unlike an
                    // active SSE disconnect, this must only release admission.
                    precondition(runtime.canSubmit(selection))
                    runtime.fixtureColdSample = { false }
                    let pending = Task { try await session.data(for: request) }
                    try await wait { !runtime.canSubmit(selection) }
                    runtime.send(localOnly: true)
                    precondition(!runtime.asking && runtime.draft == "keep this draft" && runtime.messages.isEmpty)
                    let (_, busy) = try await session.data(for: request)
                    precondition((busy as! HTTPURLResponse).statusCode == 409)
                    pending.cancel()
                    do { _ = try await pending.value; fatalError("Cooling request completed") }
                    catch let error as URLError where error.code == .cancelled {}
                    try await wait { runtime.canSubmit(selection) }
                    runtime.fixtureColdSample = nil
                    precondition(runtime.child === process && process.isRunning && runtime.fixtureAPIKey == key)
                    print("Fermion API: cooldown disconnect released admission and preserved draft, stream=\(streaming)")
                    runtime.fixtureClientMemory = gib - 1
                    let (failure, unavailable) = try await session.data(for: request)
                    precondition((unavailable as! HTTPURLResponse).statusCode == 503)
                    precondition(unavailable.mimeType == "application/json")
                    precondition(String(decoding: failure, as: UTF8.self).contains("Service Unavailable"))
                    precondition(runtime.ready && runtime.child === process && runtime.fixtureAPIKey == key)
                    runtime.fixtureClientMemory = gib
                    let (data, response) = try await session.data(for: request)
                    precondition((response as! HTTPURLResponse).statusCode == 200)
                    precondition(String(decoding: data, as: UTF8.self).contains("Привет"))
                    if streaming { precondition(String(decoding: data, as: UTF8.self).hasSuffix("data: [DONE]\n\n")) }
                    precondition(runtime.ready && runtime.child === process && runtime.fixtureAPIKey == key)
                    print("Fermion API: memory refusal and same-process retry passed, stream=\(streaming)")
                    runtime.stop()
                }
                precondition(runtime.messages.isEmpty && runtime.draft == "keep this draft")
                revoked = key
                precondition(runtime.fixtureAPIKey == nil && !runtime.servingClients && runtime.terminalExample == nil)
            } else if mode == "blank" || mode == "zero" {
                try await wait { runtime.ready }
                runtime.limit = 8
                channel.sample = { ["cpu": 71, "gpu": 58] }
                runtime.send(localOnly: true)
                precondition(runtime.asking)
                try await wait { !runtime.asking }
                precondition(runtime.ready && runtime.child === process && !runtime.problem.isEmpty)
                precondition(runtime.draft == "keep this draft" && runtime.messages.isEmpty)
                var answer = ""
                _ = try await channel.send([Message(role: "user", content: "fixture")], limit: 8) { answer += $0 }
                precondition(answer == "Привет" && runtime.child === process)
                print("Fermion: \(mode) reply preserved draft and allowed same-process retry")
                runtime.stop()
            } else if mode == "admission" {
                try await wait { runtime.ready }
                runtime.limit = 8
                runtime.fixtureColdSample = { false }
                runtime.send(localOnly: true)
                try await wait { runtime.cooling }
                runtime.cancelAnswer()
                precondition(runtime.ready && runtime.child === process && process.isRunning)
                precondition(!runtime.asking && !runtime.cooling && runtime.turnActivity.phase == .stopped)
                precondition(runtime.draft == "keep this draft" && runtime.messages.isEmpty)
                runtime.fixtureColdSample = nil
                var sampled = false
                channel.sample = {
                    sampled = true
                    try await Task.sleep(for: .seconds(5))
                    return ["cpu": 55, "gpu": 50]
                }
                runtime.send(localOnly: true)
                try await wait { sampled }
                precondition(runtime.child === process && runtime.asking)
                runtime.cancelAnswer()
                try await wait { runtime.child == nil }
                precondition(runtime.messages.isEmpty && !runtime.asking)
                print("Fermion: cancelled cooldown kept process; cancellation after retry stopped it")
            } else if mode == "rate" {
                try await wait { runtime.ready }
                runtime.limit = 8
                runtime.draft = "fixture"
                channel.sample = { ["cpu": 71, "gpu": 58] }
                runtime.send(localOnly: true)
                try await wait { !runtime.asking }
                guard let info = runtime.messages.last?.info else { fatalError("Missing reply statistics") }
                precondition(info.rate == 73.5 && info.rateEstimated == false && !info.summary.contains("≈"))
                precondition(runtime.turnMetrics.filter { $0.value == info.rateText(73.5) }.count == 1)
                precondition(runtime.draft.isEmpty)
                runtime.stop()
                print("Fermion: measured decode rate in reply and turn statistics passed")
            } else if mode == "ready" || mode == "stream" {
                try await wait { runtime.ready }
                precondition(runtime.status.context == 32768)
                let catalog = Catalog()
                catalog.useWorkspaceFixture(server: true, miraiFree: 26 * gib)
                let web = WebChat(runtime: runtime, catalog: catalog)
                runtime.fermionEffort = "high"
                var snapshots = 0
                web.testDelivery = { _, data in
                    let state = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
                    precondition(state["contextWindow"] as? Int == 32768 && state["model"] as? String == "Neutrino-2")
                    precondition(state["effort"] as? String == "high" && state["profile"] as? String == "")
                    precondition(state["vision"] as? Bool == false && state["loadedEngine"] as? String == "Fermion Metal")
                    snapshots += 1
                }
                web.simulateUpdate([UUID(), UUID()])
                precondition(snapshots == 2)
                precondition(runtime.apiModel == "neutrino-2" && !runtime.servingClients && runtime.status.model == "Neutrino-2")
                var output = ""
                channel.sample = { ["cpu": 71, "gpu": 58] }
                if mode == "ready" {
                    let oversized = String(repeating: "x", count: 256 * 1024)
                    runtime.draft = oversized
                    do {
                        _ = try await channel.send([Message(role: "user", content: runtime.draft)], limit: 8) { _ in
                            fatalError("Rejected request reached the worker")
                        }
                        fatalError("Oversized request accepted")
                    } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                        runtime.handleTurnFailure(error)
                    }
                    precondition(runtime.ready && runtime.child === process && process.isRunning)
                    precondition(runtime.draft == oversized && runtime.messages.isEmpty && !runtime.problem.isEmpty)
                    runtime.draft = "keep this draft"
                }
                do {
                    let usage = try await channel.send([Message(role: "user", content: "fixture")], limit: 8) { delta in
                        output += delta
                        if mode == "stream" { runtime.stop() }
                    }
                    precondition(mode == "ready" && usage.completion_tokens == 1 && usage.prompt_tokens == 20659)
                    precondition(usage.decodeRate == nil)
                    precondition(channel.lastBalance?["cpu_peak_c"] == 71 && channel.lastBalance?["gpu_peak_c"] == 58)
                } catch {
                    guard mode == "stream" else { throw error }
                }
                precondition(output == "Привет")
                if mode == "ready" {
                    precondition(runtime.child === process && process.isRunning)
                    runtime.handleTurnFailure(URLError(.networkConnectionLost))
                    precondition(!runtime.ready)
                    print("Fermion: oversized draft preserved, same-process retry and transport failure passed")
                }
            }
            if mode == "pending" { runtime.stop() }
            if timeouts.contains(mode) {
                try await wait { runtime.child == nil || runtime.ready }
                precondition(!runtime.ready && runtime.problem == text("Fermion load timeout.", "Превышено время загрузки Fermion."))
                print("Fermion: load deadline rejected \(mode) helper")
            }
            try await wait { runtime.child == nil }
            precondition(selection.optimized && selection.restoredFromFermion && selection.selection == original)
            precondition(!process.isRunning && !runtime.ready && runtime.draft == (mode == "rate" ? "" : "keep this draft"))
            if mode == "wrong" || mode == "mismatch" { precondition(!runtime.problem.isEmpty) }
        }
        print("Fermion: offline process, cancellation, incompatible version, exclusive ownership and restart passed")
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--model-dir" {
            let mode = URL(fileURLWithPath: CommandLine.arguments[2]).lastPathComponent
            let env = ProcessInfo.processInfo.environment
            precondition(env["FERMION_BACKEND"] == "metal" && env["HF_HUB_OFFLINE"] == "1")
            precondition(env["COLLIDER_NO_PREFIX_CACHE"] == "1" && env["PYTHONPATH"] == nil)
            precondition(env["FERMION_CONV_SPILL_GB"] == "0")
            if mode == "partial" {
                print(#"{"ready":true"#, terminator: "")
                fflush(stdout)
            } else if mode != "pending" && mode != "silent" {
                let version = mode == "wrong" ? "0.0" : "0.3.46"
                precondition(Array(CommandLine.arguments.suffix(2)) == ["--context", "32768"])
                let context = mode == "mismatch" ? 4096 : 32768
                print(#"{"ready":true,"backend":"metal","version":"\#(version)","context":\#(context)}"#)
                fflush(stdout)
            }
            if mode == "admission" {
                let request = try JSONSerialization.jsonObject(with: Data(readLine()!.utf8)) as! [String: Any]
                precondition(request["messages"] as? [[String: String]] == [["role":"user", "content":"keep this draft"]])
                print(#"{"sample":true}"#)
                fflush(stdout)
                _ = readLine()
                return
            }
            if mode == "blank" || mode == "zero" {
                let request = try JSONSerialization.jsonObject(with: Data(readLine()!.utf8)) as! [String: Any]
                precondition(request["messages"] as? [[String: String]] == [["role":"user", "content":"keep this draft"]])
                if mode == "zero" {
                    print(#"{"sample":true}"#)
                    fflush(stdout)
                    precondition(readLine() != nil)
                    print(#"{"prompt_tokens":3,"completion_tokens":0}"#)
                } else {
                    print(#"{"delta":" \n\t"}"#)
                    print(#"{"prompt_tokens":3,"completion_tokens":8}"#)
                }
                fflush(stdout)
            }
            if let line = readLine() {
                let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
                precondition(request["max_tokens"] as? Int == 8)
                precondition(request["messages"] as? [[String: String]] == [["role": "user", "content": "fixture"]])
                print(#"{"sample":true}"#)
                fflush(stdout)
                let pair = try JSONDecoder().decode([String: Float].self, from: Data(readLine()!.utf8))
                precondition(pair == ["cpu": 71, "gpu": 58])
                print(#"{"delta":"Привет"}"#)
                if mode == "rate" {
                    print(#"{"prompt_tokens":3,"completion_tokens":4,"balance":{"decode_tps":73.5}}"#)
                } else if ["ready", "api", "blank", "zero"].contains(mode) {
                    print(#"{"prompt_tokens":20659,"completion_tokens":1,"balance":{"cpu_peak_c":71,"gpu_peak_c":58,"decode_tps":99}}"#)
                }
                fflush(stdout)
                _ = readLine()
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--project-restart" {
            precondition(CommandLine.arguments.count == 4)
            let root = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true).resolvingSymlinksInPath()
            try checkProjectRestart(CommandLine.arguments[2], in: root)
            return
        }
        try await checkSensorDeadline()
        try await checkFermionLifecycle()
        try await checkFermionPipe()
        try checkLoadedSessions()
        try await checkStream()
        try checkExperience()
        try await checkUpdates()
        try await checkSmartSelect()
        try await checkLocalCandidates()
        try checkChatTimingAndHistory()
        let reply = LiveReply()
        reply.reset()
        reply.reasoning = "thinking"
        reply.append(" \n\t\u{00a0}")
        precondition(!reply.hasAnswerText)
        await reply.finish()
        precondition(reply.interruptedText.isEmpty)
        precondition(reply.firstTextAt == nil && reply.firstTextSeconds == nil)
        let beforeText = ContinuousClock.now
        reply.append("a")
        precondition(reply.hasAnswerText)
        await reply.finish()
        precondition(reply.interruptedText == " \n\t\u{00a0}a")
        guard let first = reply.firstTextAt else { fatalError("Missing first answer frame") }
        precondition(first >= beforeText && first <= ContinuousClock.now)
        reply.append("b")
        await reply.finish()
        precondition(reply.firstTextAt == first)
        reply.reset()
        precondition(!reply.hasAnswerText)
        precondition(reply.firstTextAt == nil && reply.firstTextSeconds == nil)
        checkPortReuse()
        let muse = GGUFModel(file: URL(fileURLWithPath: "/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"), size: 15_686_273_440, museGlimmer: true)
        precondition(muse.museGlimmer && GGUFModel.candidate(muse.file.lastPathComponent))
        precondition(!GGUFModel.candidate("extra/dflash-" + muse.file.lastPathComponent))
        precondition(!GGUFModel.candidate("mmproj-" + muse.file.lastPathComponent))
        precondition(muse.estimate(available: 19*gib).status == "BLOCKED")
        precondition(muse.estimate(available: 20*gib).status == "PREFLIGHT_OK")
        let suite = "studio-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let last = LastModel(defaults: defaults)
        let root = URL(fileURLWithPath: "/models")
        let other = GGUFModel(file: root.appendingPathComponent(muse.file.lastPathComponent),
                              size: muse.size, museGlimmer: true)
        last.remember(other.file, mode: "gguf")
        precondition(last.restore(root: root, files: [muse, other], entries: []) == .gguf(other.id))
        precondition(last.restore(root: root, files: [muse], entries: []) == nil)
        let folder = ModelFolder(name: "demo", missing: [], mlx: false)
        last.remember(root.appendingPathComponent(folder.name), mode: "server")
        precondition(last.restore(root: root, files: [], entries: [folder]) == .folder("demo", server: true))
        precondition(last.restore(root: root.appendingPathComponent("another"), files: [], entries: [folder]) == nil)
        let broken = ModelFolder(name: "demo", missing: ["config.json"], mlx: false)
        precondition(last.restore(root: root, files: [], entries: [broken]) == nil)
        if let root = ProcessInfo.processInfo.environment["ZUN_MUSE_GGUF_ROOT"] {
            let models = GGUFModel.scan(URL(fileURLWithPath: root, isDirectory: true))
            let local = models.filter { $0.museGlimmer && $0.size == muse.size }
            precondition(local.count == 1)
            let plan = try local[0].preflight(.init()).plan
            print("Muse GGUF catalog:", local[0].title, plan.status, plan.summary)
        }
        let end = try JSONDecoder().decode(Completion.self, from: Data(#"{"choices":[{"finish_reason":"length"}]}"#.utf8))
        precondition(end.choices?.first?.finish_reason == "length")
        let overflow = Completion.failure(status: 400, data: Data(
            #"{"error":{"type":"exceed_context_size_error","message":"private prompt"}}"#.utf8))
        precondition(overflow.localizedDescription.contains(text("new chat", "новый чат")))
        precondition(!overflow.localizedDescription.contains("private prompt"))
        let invalid = Completion.failure(status: 503, data: Data("private path".utf8))
        precondition(invalid.localizedDescription.contains("503") && !invalid.localizedDescription.contains("private"))
        let stats = try JSONDecoder().decode(Completion.self, from: Data("""
        {"choices":[],"usage":{"prompt_tokens":42,"completion_tokens":9,"prompt_tokens_details":{"cached_tokens":3}},
         "timings":{"prompt_ms":125.5,"predicted_n":9,"predicted_per_second":12.5}}
        """.utf8))
        precondition(stats.choices?.isEmpty == true && stats.usage?.completion_tokens == 9)
        precondition(stats.usage?.prompt_tokens_details?.cached_tokens == 3 && stats.timings?.decodeRate == 12.5)
        precondition(Completion.Timings(prompt_ms: nil, predicted_n: 1, predicted_per_second: 9999).decodeRate == nil)
        let estimate = Estimate(qwen4: nil, context: 4096, weightsBytes: 18*gib, kvBytes: gib,
                                historyBytes: 0, reserveBytes: 3*gib, totalBytes: 22*gib)
        func plan(_ kind: String, _ free: Int64?) throws -> ServerPlan {
            let weights = Weights(fileBytes: 18*gib, tensors: 100, shards: 4, modelType: kind, bits: 4)
            return try MLXChat.plan(inspection: Inspection(weights: weights, estimate: estimate), name: "test", free: free)
        }
        let low = try plan("qwen3_5", 19*gib)
        precondition(low.status == "BLOCKED" && low.problems.isEmpty)
        precondition(low.memory_estimate?.scenarios.first?.margin_gib == -3)
        let fits = try plan("qwen3_5", 22*gib)
        precondition(fits.status == "PREFLIGHT_OK")
        let unsupported = try plan("qwen4_moe", 32*gib)
        precondition(unsupported.status == "BLOCKED" && !unsupported.problems.isEmpty)
        precondition((try? plan("qwen3_5", nil)) == nil)
        let model = HubModel(id: "example/tiny", downloads: nil, tags: nil, safetensors: nil)
        let digest = String(repeating: "a", count: 64)
        let revision = String(repeating: "b", count: 40)
        let link = "https://huggingface.co/example/tiny"
        func repository(_ files: [[String: Any]], sha: String, config: Any) throws -> HubManifest {
            let data = try JSONSerialization.data(withJSONObject: [
                "sha": sha, "library_name": "mlx", "config": config, "siblings": files
            ])
            return try JSONDecoder().decode(HubManifest.self, from: data)
        }
        let gguf: [String: Any] = ["rfilename": "v1/Q4 K.gguf", "size": 1024,
                                   "lfs": ["size": 1024, "sha256": digest.uppercased()]]
        let wrongSize: [String: Any] = ["rfilename": "bad.gguf", "size": 1024,
                                        "lfs": ["size": 1023, "sha256": digest]]
        let badMetadata: [String: Any] = ["rfilename": "config.json", "size": 6, "blobId": 123]
        let mixed = try repository([gguf, gguf, wrongSize, badMetadata], sha: revision, config: "invalid")
        let pinned = HubSelection(link: "\(link)/blob/\(revision)/v1/Q4%20K.gguf?download=true#preview")!
        let (matches, unsupportedMLX) = mixed.choices(for: pinned)
        precondition(matches.count == 1 && unsupportedMLX == nil)
        let variant = matches[0]
        precondition(variant.asset.hash == digest && variant.asset.name == "Q4 K.gguf" && variant.revision == revision)
        for path in ["resolve/main/v1/Q4%20K.gguf", "tree/main/"] {
            let result = mixed.choices(for: HubSelection(link: "\(link)/\(path)")!)
            precondition(result.0.count == 1 && result.1 == nil)
        }
        precondition(mixed.choices(for: HubSelection(link: "\(link)/blob/main/v2/Q4%20K.gguf")!).0.isEmpty)
        let changed = try repository([gguf], sha: String(repeating: "c", count: 40), config: [:] as [String: String])
        precondition(changed.choices(for: pinned).0.isEmpty)
        precondition((try? repository([gguf], sha: digest, config: "invalid")) == nil)
        for path in ["../x.gguf", "%2e%2e/x.gguf", "sub%2Fx.gguf", "mmproj-x.gguf", "dflash-x.gguf",
                     "x-00001-of-00002.gguf", "x.py", ""] {
            precondition(HubSelection(link: "\(link)/resolve/main/\(path)") == nil)
        }
        precondition(HubSelection(link: "https://huggingface.co.example.org/example/tiny") == nil)
        precondition(HubSelection(link: "\(link)/resolve/unknown/file.gguf") == nil)
        let duplicate = GGUFModel(file: root.appendingPathComponent("Q4 K.gguf"), size: 1024, museGlimmer: false)
        let verified = GGUFModel(file: root.appendingPathComponent(variant.folder).appendingPathComponent("renamed.gguf"),
                                 size: 1024, museGlimmer: false)
        precondition(variant.installed(in: [duplicate, verified])?.id == verified.id)
        precondition(variant.installed(in: [duplicate]) == nil)
        let weights = "model.safetensors"
        let index = "model.safetensors.index.json"
        func manifest(_ name: String, hash: String, extra: [String] = [],
                      second: (name: String, hash: String)? = nil) throws -> MLXBundle {
            var files: [[String: Any]] = [
                ["rfilename": name, "size": 42, "lfs": ["size": 42, "sha256": hash]]
            ]
            if let second {
                files.append(["rfilename": second.name, "size": 42, "lfs": ["size": 42, "sha256": second.hash]])
            }
            for path in ["config.json", "tokenizer.json", "tokenizer_config.json", "custom.py", "../config.json"] + extra {
                files.append(["rfilename": path, "size": 6, "blobId": revision])
            }
            let info = try repository(files + [gguf], sha: revision, config: ["model_type": "qwen2"])
            let (variants, bundle) = info.choices(for: HubSelection(model))
            precondition(variants.count == 1 && info.choices(for: pinned).1 == nil)
            guard let bundle else { throw InklingSource.Failure.integrity }
            return bundle
        }
        let bundle = try manifest(weights, hash: digest)
        precondition(bundle.total == 60 && bundle.assets.count == 4 && bundle.assets.last?.name == weights)
        precondition((try? manifest(weights, hash: revision)) == nil)
        precondition((try? manifest("model/../model.safetensors", hash: digest)) == nil)
        precondition((try? manifest(weights, hash: digest, extra: ["config.json"])) == nil)
        let part = "model-00001-of-00001.safetensors"
        precondition((try? manifest(part, hash: digest)) == nil)
        let split = try manifest(part, hash: digest, extra: [index])
        let one = "model-00001-of-00002.safetensors"
        let two = "model-00002-of-00002.safetensors"
        let otherHash = String(repeating: "b", count: 64)
        let reversed = try manifest(two, hash: otherHash, extra: [index], second: (one, digest))
        precondition(reversed.total == 108 && reversed.assets.count == 6)
        precondition((try? manifest(one, hash: digest, extra: [index])) == nil)
        for (name, hash) in [("model-00000-of-00002.safetensors", otherHash),
                             ("model-00003-of-00002.safetensors", otherHash),
                             ("model-00002-of-00003.safetensors", otherHash),
                             (weights, otherHash), (two, digest.uppercased())] {
            precondition((try? manifest(one, hash: digest, extra: [index], second: (name, hash))) == nil)
        }
        let fs = FileManager.default
        let tmp = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: tmp) }
        try checkGGUF(tmp, officialName: muse.file.lastPathComponent)
        func write(_ file: String, _ body: String) throws {
            try Data(body.utf8).write(to: tmp.appendingPathComponent(file))
        }
        func config(bits: String = "4", group: String = "64", trust: String = "false") throws {
            try write("config.json", """
                {"model_type":"qwen2","trust_remote_code":\(trust),"quantization":{"bits":\(bits),"group_size":\(group)}}
                """)
        }
        try write("config.json", #"{"model_type":"qwen2","quantization":{"bits":4,"group_size":64}}"#)
        try write("tokenizer_config.json", #"{"chat_template":"test"}"#)
        try bundle.validateMetadata(tmp)
        for bits in ["4.0", "4e0", "4.0000000000000001", #""4""#, #"4,"b\u0069ts":4"#] {
            try config(bits: bits)
            precondition((try? bundle.validateMetadata(tmp)) == nil)
        }
        try config(group: "64.0")
        precondition((try? bundle.validateMetadata(tmp)) == nil)
        for trust in ["true", "0", #""false""#] {
            try config(trust: trust)
            precondition((try? bundle.validateMetadata(tmp)) == nil)
            try config()
            try write("tokenizer_config.json", #"{"chat_template":"test","trust_remote_code":\#(trust)}"#)
            precondition((try? bundle.validateMetadata(tmp)) == nil)
            try write("tokenizer_config.json", #"{"chat_template":"test"}"#)
        }
        try config()
        try write("tokenizer_config.json", #"{"chat_template":"a","chat_template":"b"}"#)
        precondition((try? bundle.validateMetadata(tmp)) == nil)
        try write("tokenizer_config.json", #"{"chat_template":"test","trust_remote_code":false}"#)
        try bundle.validateMetadata(tmp)
        print("MLX config: integer quantization, duplicate keys, explicit false and retry passed")
        let templateName = "chat_template.jinja"
        let standalone = try manifest(weights, hash: digest, extra: [templateName])
        let templateURL = tmp.appendingPathComponent(templateName)
        // A valid inline template must not mask a broken standalone file.
        precondition((try? standalone.validateMetadata(tmp)) == nil)
        for data in [Data(), Data([0xff]), Data("\u{FEFF} \n\t".utf8), Data("x\0y".utf8)] {
            try data.write(to: templateURL)
            precondition((try? standalone.validateMetadata(tmp)) == nil)
        }
        try write(templateName, "Привет, {{ messages[0].content }}")
        for body in ["{}", #"{"chat_template":" \t\n"}"#, #"{"chat_template":"x\u0000y"}"#] {
            try write("tokenizer_config.json", body)
            precondition((try? bundle.validateMetadata(tmp)) == nil)
            try standalone.validateMetadata(tmp)
        }
        try fs.removeItem(at: templateURL)
        try write("tokenizer_config.json", #"{"chat_template":"{{ messages[0].content }}"}"#)
        try bundle.validateMetadata(tmp)
        print("MLX template: standalone priority, UTF-8, blank, NUL and inline retry passed")
        try write(index, #"{"weight_map":{"x":"absent.safetensors"}}"#)
        precondition((try? split.validateMetadata(tmp)) == nil)
        try write(index, "{\"weight_map\":{\"x\":\"\(part)\"}}")
        try split.validateMetadata(tmp)
        for invalid in [
            #"{"weight_map":{"":"\#(part)"}}"#,
            #"{"weight_map":{"x":"\#(part)","x":"\#(part)"}}"#,
            #"{"weight_map":{"x":"\#(part)","\u0078":"\#(part)"}}"#,
            #"{"weight_map":{"x":"\#(part)"},"weight_map":{"y":"\#(part)"}}"#,
            #"{"metadata":[{"a":1,"a":2}],"weight_map":{"x":"\#(part)"}}"#
        ] {
            try write(index, invalid)
            precondition((try? split.validateMetadata(tmp)) == nil)
        }
        try write(index, #"{"metadata":[{"note":"a\":b\\"}],"weight_map":{"слой:1":"\#(part)","x":"\#(part)"}}"#)
        try split.validateMetadata(tmp)
        print("MLX index: empty, duplicate, escaped and nested keys, shared shard and quoted colons passed")
        precondition((try? reversed.validateMetadata(tmp)) == nil)
        try write(index, "{\"weight_map\":{\"x\":\"\(one)\",\"y\":\"\(two)\"}}")
        try reversed.validateMetadata(tmp)
        print("MLX shards: complete unordered pair, numbering, digest conflicts, index and GGUF fallback passed")
        try write("tokenizer_config.json", #"{"auto_map":{"x":"custom"},"chat_template":"test"}"#)
        precondition((try? bundle.validateMetadata(tmp)) == nil)
        let blob = InklingSource.Asset(name: "merges.txt", size: 6, hash: "ce013625030ba8dba906f756967f9e9ca394464a")
        try write(blob.name, "hello\n")
        try blob.verify(tmp.appendingPathComponent(blob.name))
        try write(blob.name, "hEllo\n")
        precondition((try? blob.verify(tmp.appendingPathComponent(blob.name))) == nil)
        print("Shared GGUF/MLX manifest, pinned selection, metadata gate and Git blob checks passed")
        try checkQwenDownloadBudget()
        try await checkResume(tmp)
        let neutrino = tmp.appendingPathComponent("neutrino")
        try fs.createDirectory(at: neutrino, withIntermediateDirectories: false)
        try await checkResume(neutrino, name: NeutrinoBundle.weights.name)
        try await checkNeutrino(neutrino.resolvingSymlinksInPath())
    }

    static func checkPortReuse() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        precondition(listener >= 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint in
                precondition(Darwin.bind(listener, endpoint, length) == 0)
                precondition(getsockname(listener, endpoint, &length) == 0)
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        precondition(listen(listener, 2) == 0)
        precondition(!GGUFModel.portAvailable(port))
        close(listener)
        precondition(GGUFModel.portAvailable(port))
    }

    @MainActor static func checkProjectReplies(file: URL, project: LocalProject, record: ChatRecord) throws {
        let reply = record.messages[1]
        let created = try LocalProject.saveReply(reply, named: "Summary", project: nil, newTitle: "Drafts", to: file)
        let saved = try LocalProject.saveReply(reply, named: "Summary.md", project: project.id, newTitle: "", to: file)
        let items = try LocalProject.read(file)
        precondition(saved == project.id && items.map(\.id) == [created, saved])
        precondition(items[0].notes.count == 1 && items[1].notes.count == 2)
        precondition(items[1].notes.last?.content == "private")
        precondition(items.allSatisfy { $0.notes.first?.name == "Summary.md" && $0.notes.first?.content == "ok" })
        let data = try Data(contentsOf: file)
        let json = String(decoding: data, as: UTF8.self)
        precondition(!json.contains("not stored") && !json.contains("пример") && !json.contains("gpuPeak"))
        for (message, id) in [(record.messages[0], saved), (reply, UUID()),
                              (Message(role: "assistant", content: String(repeating: "x", count: LocalDocument.maxInput + 1)), saved)] {
            do {
                _ = try LocalProject.saveReply(message, named: "Test", project: id, newTitle: "", to: file)
                fatalError("invalid project reply accepted")
            } catch {}
        }
        let after = try Data(contentsOf: file)
        precondition(after == data)
        var edit = ProjectNoteEdit(project: created, original: items[0].notes[0])
        precondition(!edit.changed)
        var stale = edit
        edit.name = "Renamed.md"
        edit.content = "Пример 🌿\n\n```swift\nprint(42)\n```"
        let updated = try edit.save(to: file)
        precondition(updated[0].notes[0].id == items[0].notes[0].id && updated[0].notes[0].content == edit.content)
        stale.content = "Second edit"
        do {
            _ = try stale.save(to: file)
            fatalError("stale edit overwrote a newer note")
        } catch is ProjectNoteEdit.Conflict {}
        let copied = try stale.save(to: file, asCopy: true)
        precondition(copied[0].notes.map(\.content) == [stale.content, edit.content])
        precondition(copied[0].notes[0].id != copied[0].notes[1].id)
        var fresh = ProjectNoteEdit(project: saved)
        fresh.name = "Ideas"
        fresh.content = "  \n"
        precondition(!fresh.valid)
        fresh.content = String(repeating: "я", count: LocalDocument.maxInput / 2 + 1)
        precondition(!fresh.valid)
        fresh.content = "New note"
        let added = try fresh.save(to: file)
        precondition(added[1].notes.first?.content == fresh.content && added[0].notes.count == 2)
    }

    @MainActor static func checkDocumentReview(in folder: URL) throws {
        let url = folder.appendingPathComponent("fixture.pdf")
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { throw CocoaError(.fileWriteUnknown) }
        for line in ["Private first page", "Review the invoice"] {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 20, y: 140)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line,
                attributes: [.font: NSFont.systemFont(ofSize: 14)])), context)
            context.endPDFPage()
        }
        context.closePDF()
        let doc = try DocumentExcerpts.read([url])
        let results = doc.matching("INVOICE")
        precondition(doc.pageCount == 2 && results.count == 1 && results[0].page == 2)
        let chat = Runtime()
        chat.lookupMode = .once
        chat.draft = "Summarize"
        precondition(!chat.insertExcerpt(String(repeating: "я", count: 4097)))
        precondition(chat.draft == "Summarize" && !chat.importedText)
        precondition(chat.insertExcerpt(results[0].excerpt))
        precondition(chat.importedText && chat.lookupMode == .off && !chat.asking && chat.messages.isEmpty)
        precondition(chat.draft.hasPrefix("Summarize\n\n[PDF") && chat.draft.contains("invoice"))
        precondition(!chat.draft.contains("Private") && !chat.draft.contains(url.lastPathComponent))
        let attached = Runtime()
        attached.draft = "Сравни"
        precondition(attached.insertExcerpt("Строка\r\n🦊") && attached.insertExcerpt("京都"))
        attached.composerQuestion = "Сравни оба фрагмента"
        precondition(attached.draft.utf8.elementsEqual("Сравни оба фрагмента\n\nСтрока\r\n🦊\n\n京都".utf8))
        attached.removeExcerpt()
        precondition(attached.draft == "Сравни оба фрагмента" && !attached.importedText)
        precondition(attached.insertExcerpt("private"))
        attached.draft += " edited in Quick"
        let edited = attached.draft
        attached.removeExcerpt()
        precondition(attached.draft == edited && attached.pendingExcerpt == nil && attached.importedText)
        precondition(attached.insertExcerpt("new"))
        attached.removeExcerpt()
        precondition(attached.draft == edited && attached.importedText)
        attached.draft = ""
        precondition(attached.insertExcerpt("Only text") && attached.composerQuestion.isEmpty)
        attached.removeExcerpt()
        precondition(attached.draft.isEmpty && !attached.hasUnfinishedChat)
        let selection = UUID()
        attached.draft = "Сравни"
        let prefix = String(repeating: "я", count: 4093)
        precondition(attached.insertExcerpt(prefix, canvas: selection))
        precondition(attached.remainingExcerptBytes == 4)
        let beforeOverflow = attached.draft
        precondition(!attached.insertExcerpt("🦊!"))
        precondition(attached.draft.utf8.elementsEqual(beforeOverflow.utf8) && attached.canvasID == selection)
        precondition(attached.importedText && attached.lookupMode == .off)
        precondition(attached.insertExcerpt("🦊") && attached.remainingExcerptBytes == 0)
        precondition(attached.pendingExcerpt?.utf8.count == DocumentExcerpts.draftLimit)
        precondition(!attached.insertExcerpt("a") && attached.composerQuestion == "Сравни")
        attached.removeExcerpt()
        precondition(attached.remainingExcerptBytes == DocumentExcerpts.draftLimit && attached.draft == "Сравни")
        let link = folder.appendingPathComponent("linked.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        precondition((try? DocumentExcerpts.read([link])) == nil)
        let notes = folder.appendingPathComponent("private-name.md")
        try Data((String(repeating: "Проект ", count: 1000) + "invoice N72").utf8).write(to: notes)
        let combined = try DocumentExcerpts.read([url, notes])
        let canvas = LocalDocument()
        let editSession = Runtime()
        let editDoc = LocalDocument()
        let sourceText = "🦊 фраза\r\nфраза!"
        editDoc.content = sourceText
        let selected = (sourceText as NSString).range(of: "фраза", options: .backwards)
        editSession.draft = "Сократи"
        precondition(editDoc.attach(selected, to: editSession))
        precondition(editSession.pendingExcerpt == "фраза" && editSession.composerQuestion == "Сократи")
        let editID = editSession.canvasID!
        editSession.composerQuestion += " текст"
        precondition(editSession.canvasID == editID)
        let turnsForEdit = [Message(role: "user", content: editSession.draft, canvasID: editID),
                            Message(role: "assistant", content: "слово")]
        let proposed = editDoc.proposal(in: turnsForEdit)!
        let encodedEdit = try JSONEncoder().encode(turnsForEdit)
        precondition(!String(decoding: encodedEdit, as: UTF8.self).contains(editID.uuidString))
        editSession.removeExcerpt()
        precondition(editSession.canvasID == nil && editSession.draft == "Сократи текст")
        precondition(editDoc.accept(proposed, in: turnsForEdit))
        precondition(editDoc.content == "🦊 фраза\r\nслово!" && editDoc.versions.first?.body == sourceText)
        precondition(!editDoc.accept(proposed, in: turnsForEdit))
        editDoc.restore(editDoc.versions[0])
        precondition(editDoc.attach(selected, to: editSession))
        precondition(editDoc.proposal(in: turnsForEdit) == nil)
        var nextTurns = turnsForEdit
        nextTurns[0].canvasID = editSession.canvasID
        let stale = editDoc.proposal(in: nextTurns)!
        editDoc.content += "?"
        precondition(!editDoc.accept(stale, in: nextTurns))
        let diff = CanvasDiff("a\r\nb\nc\n", "a\r\nB\nc\n\n")!
        precondition(diff.added == 2 && diff.removed == 1)
        precondition(diff.rows.map(\.kind) == [.same, .removed, .added, .same, .added])
        precondition(diff.rows.map(\.number) == [1, 2, 2, 3, 4])
        precondition(CanvasDiff("e\u{301}", "é")?.removed == 1)
        precondition(CanvasDiff("a\r\n", "a\n")?.added == 1)
        precondition(CanvasDiff("a", "a\n")?.removed == 1)
        precondition(CanvasDiff("", "🦊")?.added == 1 && CanvasDiff("a", "")?.removed == 1)
        precondition(CanvasDiff("", String(repeating: "\n", count: 1001)) == nil)
        precondition(CanvasDiff(String(repeating: "x", count: 4097), "") == nil)
        canvas.content = "e\u{301}\r\n🦊"
        canvas.checkpoint()
        let firstVersion = canvas.versions[0]
        canvas.content = "é\r\n🦊"
        canvas.restore(firstVersion)
        precondition(canvas.content.utf8.elementsEqual(firstVersion.body.utf8))
        precondition(canvas.versions[0].body.utf8.elementsEqual("é\r\n🦊".utf8))
        for i in 1...10 { canvas.content = "\(i)"; canvas.checkpoint() }
        precondition(canvas.versions.count == 8 && canvas.versions.last?.body == "3")
        try canvas.load(nil)
        canvas.restore(firstVersion)
        precondition(canvas.versions.isEmpty && canvas.content.isEmpty)
        let document = LocalDocument()
        try document.load(notes)
        let original = document.content
        let searchable = LocalProject.Note(name: "report.md", content: String(repeating: "Пример ", count: 40) + "\r\nТест 🦊 Киото\nКонец")
        precondition(searchable.preview(matching: "киото") == "…Тест 🦊 Киото")
        precondition(searchable.preview(matching: "report") != nil && searchable.preview(matching: "absent") == nil)
        let projectSource = DocumentReview.Source.project([
            .init(name: "private.md", content: original),
            .init(name: "empty.txt", content: "  \n"),
            .init(name: "private.md", content: "Invoice N99")
        ])
        let passages = try projectSource.read()
        let found = passages.matching("INVOICE")
        precondition(found.map(\.fileIndex) == [0, 2] && found[0].part > 1)
        precondition(passages.matching("n72", file: 2).isEmpty)
        precondition(found[1].excerpt.contains("#3") && !found[1].excerpt.contains("private.md"))
        let draftSession = Runtime()
        draftSession.draft = "Compare"
        draftSession.lookupMode = .once
        draftSession.dictating = true
        precondition(!draftSession.insertExcerpt(found[1].excerpt) && draftSession.draft == "Compare")
        draftSession.dictating = false
        precondition(draftSession.insertExcerpt(found[1].excerpt))
        precondition(draftSession.draft == "Compare\n\n" + found[1].excerpt && draftSession.lookupMode == .off)
        precondition(!draftSession.asking && draftSession.messages.isEmpty)
        precondition(!document.changed && original.contains("N72"))
        document.append("Текст ответа")
        precondition(document.changed && document.content == original + "\n\nТекст ответа")
        do { try document.load(link); fatalError("unexpected editor import") } catch {}
        precondition(document.changed && document.content.hasSuffix("Текст ответа"))
        do { try document.export(to: folder); fatalError("unexpected editor save") } catch {}
        precondition(document.changed && document.name == notes.lastPathComponent)
        let copy = folder.appendingPathComponent("edited.md")
        try document.export(to: copy)
        let untouched = try ChatStorage.readText(notes, limit: LocalDocument.maxInput)
        let saved = try ChatStorage.readText(copy, limit: LocalDocument.maxInput)
        precondition(!document.changed && untouched == original && saved == document.content)
        try document.load(nil)
        precondition(document.content.isEmpty && !document.changed)
        let blank = folder.appendingPathComponent("blank.txt")
        try Data().write(to: blank)
        try document.load(blank)
        precondition(document.content.isEmpty && document.name == "blank.txt" && !document.changed)
        precondition((try? ChatStorage.readText(blank)) == nil)
        let hits = combined.matching("INVOICE")
        precondition(hits.map(\.fileIndex) == [0, 1] && hits[0].page == 2 && hits[1].page == nil)
        precondition(hits[1].preview("invoice").contains("N72"))
        precondition(!hits[1].excerpt.contains(notes.lastPathComponent) && hits[1].excerpt.contains("#2"))
        precondition(combined.matching("invoice", file: 0).count == 1)
        precondition(combined.matching("Private", file: 1).isEmpty)
        precondition((try? DocumentExcerpts.read([notes, link])) == nil)
        precondition((try? DocumentExcerpts.read([notes, notes])) == nil)
        let oversized = folder.appendingPathComponent("large.txt")
        try Data(repeating: 65, count: 4 << 20).write(to: oversized)
        precondition((try? DocumentExcerpts.read([notes, oversized])) == nil)
    }

    @MainActor static func checkGGUF(_ tmp: URL, officialName: String) throws {
        var header = Data("GGUF".utf8)
        func integer<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        func string(_ value: String) {
            integer(UInt64(value.utf8.count))
            header.append(contentsOf: value.utf8)
        }
        integer(UInt32(3)); integer(UInt64(731)); integer(UInt64(4))
        string("general.name"); integer(UInt32(8)); string("renamed")
        string("general.architecture"); integer(UInt32(8)); string("muse-glimmer")
        string("muse-glimmer.block_count"); integer(UInt32(4)); integer(UInt32(52))
        string("muse-glimmer.embedding_length"); integer(UInt32(4)); integer(UInt32(6656))
        let renamed = tmp.appendingPathComponent("renamed.gguf")
        try header.write(to: renamed)
        let model = try GGUFModel.inspect(renamed)
        precondition(model.museGlimmer)
        header[header.count - 1] = 1
        try header.write(to: renamed)
        precondition((try? model.preflight(.init())) == nil)
        let impostor = tmp.appendingPathComponent(officialName)
        header.removeSubrange(24...)
        integer(UInt64.max)
        try header.write(to: impostor)
        let generic = try GGUFModel.inspect(impostor)
        precondition(!generic.museGlimmer)
        precondition(generic.contexts == [4096])
        header.removeSubrange(16...)
        integer(UInt64(7))
        string("general.architecture"); integer(UInt32(8)); string("qwen3")
        string("general.tags"); integer(UInt32(9)); integer(UInt32(8)); integer(UInt64(1)); string("chat")
        func field(_ key: String, _ value: UInt32) {
            string("qwen3." + key); integer(UInt32(4)); integer(value)
        }
        field("context_length", 24576)
        field("block_count", 36)
        field("attention.head_count_kv", 8)
        field("attention.key_length", 128)
        field("attention.value_length", 128)
        try header.write(to: renamed)
        let qwen = try GGUFModel.inspect(renamed)
        precondition(qwen.contexts == [4096, 8192, 16384])
        let runtime = Runtime()
        runtime.chooseContext(16384, for: qwen)
        runtime.chooseContext(32768, for: qwen)
        precondition(runtime.context(for: qwen) == 16384 && runtime.context(for: generic) == 4096)
        let needed = GGUFModel.budget(qwen.size) + (1728 << 20)
        let plan = qwen.estimate(available: needed, context: 16384)
        precondition(plan.status == "PREFLIGHT_OK" && plan.summary.hasPrefix("16K:"))
        precondition(qwen.estimate(available: needed - 1, context: 16384).status == "BLOCKED")
        let args = qwen.arguments(alias: "fixture", context: 16384)
        precondition(!args.contains("--cache-type-k") && !args.contains("--cache-type-v"))
        precondition(qwen.kvPayload(context: 16384, q8: false) == 2304 << 20)
        precondition(qwen.kvPayload(context: 16384, q8: true) == 1224 << 20)
        precondition(qwen.kvPayload(context: 32768, q8: true) == nil)
        runtime.chooseQ8KV(true, for: qwen)
        let compressed = runtime.options(for: qwen)
        precondition(compressed.q8KV && compressed.context == 16384)
        let compactArgs = qwen.arguments(alias: "fixture", context: 16384, cache: .small, q8KV: compressed.q8KV)
        for (flag, value) in [("--flash-attn", "on"), ("--cache-type-k", "q8_0"), ("--cache-type-v", "q8_0"), ("--cache-ram", "256")] {
            precondition(compactArgs[compactArgs.firstIndex(of: flag)! + 1] == value)
        }
        precondition(!generic.arguments(alias: "fixture", q8KV: true).contains("q8_0"))
        runtime.chooseQ8KV(false, for: qwen)
        precondition(!runtime.options(for: qwen).q8KV)
        precondition(args[args.firstIndex(of: "--ctx-size")! + 1] == "16384")
        precondition((try? qwen.preflight(.init(context: 32768))) == nil)
        precondition(runtime.context(for: qwen, available: 1) == 16384)
        runtime.chooseContext(nil, for: qwen)
        precondition(runtime.context(for: qwen, available: needed + gib) == 16384)
        precondition(runtime.context(for: qwen, available: needed + gib - 1) == 8192)
        precondition(runtime.context(for: qwen, available: nil) == 4096)
        runtime.chooseCache(.medium, for: qwen)
        precondition(runtime.context(for: qwen, available: needed + gib) == 8192)
        precondition(runtime.context(for: qwen, available: needed + gib + (512 << 20)) == 16384)
        let automatic = GGUFModel.Options(context: nil, cache: .large)
        for cache in GGUFModel.Cache.allCases {
            let free = needed + gib + cache.bytes
            let suggestion = qwen.cacheSuggestion(automatic, available: free)
            if cache == .large { precondition(suggestion == nil) }
            else { precondition(suggestion?.tokens == 16384 && suggestion?.cache == cache) }
        }
        let fixed = GGUFModel.Options(context: 16384, cache: .large)
        precondition(qwen.cacheSuggestion(fixed, available: nil) == nil)
        precondition(qwen.cacheSuggestion(fixed, available: needed - 1) == nil)
        precondition(qwen.cacheSuggestion(fixed, available: needed)?.cache == .off)
        precondition(qwen.cacheSuggestion(fixed, available: needed + (512 << 20) - 1)?.cache == .small)
        precondition(qwen.cacheSuggestion(fixed, available: needed + gib) == nil)
        precondition(runtime.options(for: generic).cache == .off)
        runtime.chooseCache(nil, for: qwen)
        precondition(runtime.options(for: qwen).cache == nil)
        let auto = runtime.options(for: qwen)
        precondition(qwen.allocation(auto, available: nil) == (4096, .off))
        precondition(qwen.allocation(auto, available: needed + gib) == (16384, .off))
        for (limit, lower) in zip(GGUFModel.Cache.allCases.dropFirst(), GGUFModel.Cache.allCases) {
            let threshold = needed + gib + limit.bytes
            precondition(runtime.allocation(for: qwen, available: threshold) == (16384, limit))
            precondition(runtime.allocation(for: qwen, available: threshold - 1) == (16384, lower))
            precondition(qwen.cacheSuggestion(auto, available: threshold) == nil)
        }
        let fixedWindow = GGUFModel.Options(context: 16384, cache: nil)
        precondition(qwen.allocation(fixedWindow, available: needed - 1) == (16384, .off))
        precondition(qwen.allocation(.init(context: 16384, cache: .small), available: needed + 4*gib) == (16384, .small))
        precondition(qwen.allocation(.init(), available: needed + 4*gib) == (4096, .off))
        precondition(qwen.estimate(available: needed, context: 16384, cache: .medium).status == "BLOCKED")
        for cache in GGUFModel.Cache.allCases {
            let command = qwen.arguments(alias: "fixture", context: 8192, cache: cache)
            precondition(command[command.firstIndex(of: "--cache-ram")! + 1] == String(cache.rawValue))
            precondition(!command.contains("--cache-disk"))
        }
        header.replaceSubrange((header.count - 4)..., with: [96, 0, 0, 0])
        try header.write(to: renamed)
        let asymmetric = try GGUFModel.inspect(renamed)
        precondition(!asymmetric.supportsQ8KV && asymmetric.contexts == qwen.contexts)
        precondition(asymmetric.kvPayload(context: 8192, q8: true) == nil)
        precondition((try? asymmetric.preflight(.init(q8KV: true))) == nil)
        header.replaceSubrange((header.count - 4)..., with: [255, 255, 255, 255])
        try header.write(to: renamed)
        let invalid = try GGUFModel.inspect(renamed)
        precondition(invalid.contexts == [4096] && runtime.context(for: invalid) == 4096)
        precondition((try? qwen.preflight(.init(context: 16384))) == nil)
        let vision = GGUFModel(file: tmp.appendingPathComponent(GGUFModel.dailyName + "-Q4_K_M.gguf"),
                               size: 5_627_044_224, museGlimmer: false)
        let visionBudget = GGUFModel.budget(vision.size) + 921_704_448 + (256 << 20)
        precondition(vision.allocation(auto, available: visionBudget + gib) == (8192, .small))
        precondition(vision.allocation(auto, available: visionBudget + gib - 1) == (8192, .off))
        runtime.chooseContext(4096, for: vision)
        runtime.chooseCache(.small, for: vision)
        precondition(runtime.context(for: vision) == 8192)
        precondition(vision.estimate(available: visionBudget - 1, cache: .small).status == "BLOCKED")
        precondition(vision.estimate(available: visionBudget, cache: .small).status == "PREFLIGHT_OK")
        let visionArgs = vision.arguments(alias: "vision", cache: .small)
        precondition(visionArgs.contains("--mmproj") && visionArgs[visionArgs.firstIndex(of: "--ctx-size")! + 1] == "8192")
        try checkProjector(vision)
    }

    private static func checkProjector(_ vision: GGUFModel) throws {
        let fs = FileManager.default
        let other = vision.file.deletingLastPathComponent().appendingPathComponent("other.bin")
        // Sparse fixtures: only the header is written, no model data.
        func sparse(_ url: URL, size: UInt64) throws {
            var bytes = Data("GGUF".utf8) + Data(repeating: 0, count: 20)
            bytes[4] = 3
            bytes[8] = 1
            try bytes.write(to: url, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: size)
        }
        func reject(_ model: GGUFModel) throws {
            do { try model.validate(); fatalError("Accepted invalid projector") }
            catch InklingSource.Failure.integrity {}
        }
        try sparse(vision.file, size: UInt64(vision.size))
        defer { try? fs.removeItem(at: vision.file) }
        let incomplete = try GGUFModel.inspect(vision.file)
        try reject(incomplete)
        try sparse(vision.projector, size: 921_704_448)
        defer { try? fs.removeItem(at: vision.projector) }
        try reject(incomplete)
        let selected = try GGUFModel.inspect(vision.file)
        try selected.validate()
        try fs.moveItem(at: vision.projector, to: other)
        defer { try? fs.removeItem(at: other) }
        try sparse(vision.projector, size: 921_704_448)
        try reject(selected)
        let refreshed = try GGUFModel.inspect(vision.file)
        precondition(refreshed.stamp?.weights == selected.stamp?.weights && refreshed.stamp != selected.stamp)
        try refreshed.validate()
        try fs.removeItem(at: vision.projector)
        try reject(refreshed)
        try fs.createSymbolicLink(at: vision.projector, withDestinationURL: other)
        try reject(GGUFModel.inspect(vision.file))
        print("GGUF projector: missing, late arrival, same-size replacement, rescan, removal and symlink passed")
    }

    static func checkNeutrino(_ folder: URL) async throws {
        let base = NeutrinoBundle.weights
        let draft = NeutrinoBundle.accelerator
        precondition(base.resumable && draft.resumable && base.hash != draft.hash)
        let total = (NeutrinoBundle.mac.base + NeutrinoBundle.mac.draft).reduce(Int64(0)) { $0 + $1.size }
        do {
            try InklingSource.checkSpace(free: total + (2 << 30), remaining: total)
            preconditionFailure("missing disk reserve")
        } catch InklingSource.Failure.space {}
        try InklingSource.checkSpace(free: total + (2 << 30) + 1, remaining: total)
        let hash = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"
        let fixture = NeutrinoBundle(base: [.init(name: base.name, size: 6, hash: hash)],
                                     draft: [.init(name: draft.name, size: 6, hash: hash)])
        let main = folder.appendingPathComponent(base.name)
        let extra = folder.appendingPathComponent(draft.name)
        let valid = Data("hello\n".utf8)
        try valid.write(to: main)
        precondition((try? fixture.inspect(folder)) == .absent)
        try valid.write(to: extra)
        precondition((try? fixture.inspect(folder)) == .verified)
        let helper = folder.appendingPathComponent("test-helper")
        try valid.write(to: helper)
        func launchFiles(_ draft: Bool) throws -> NeutrinoBundle.LaunchFiles {
            try .init(bundle: fixture, folder: folder, draft: draft, helper: helper)
        }
        let baseOnly = try launchFiles(false)
        let withDraft = try launchFiles(true)
        try withDraft.check()
        try Data("wrong\n".utf8).write(to: extra)
        try baseOnly.check()
        precondition((try? withDraft.check()) == nil)
        precondition((try? fixture.inspect(folder)) == .invalid)
        try valid.write(to: helper, options: .atomic)
        precondition((try? baseOnly.check()) == nil)
        let beforeSwap = try launchFiles(false)
        try valid.write(to: main, options: .atomic)
        precondition((try? beforeSwap.check()) == nil)
        try FileManager.default.removeItem(at: extra)
        try FileManager.default.createSymbolicLink(at: extra, withDestinationURL: main)
        precondition((try? launchFiles(true)) == nil)
        try FileManager.default.removeItem(at: helper)
        print("Neutrino: changed draft, helper and base replacement, symlink and base-only launch passed")
        precondition((try? fixture.inspect(folder)) == .invalid)
        try Data("wrong\n".utf8).write(to: main)
        precondition((try? fixture.inspect(folder)) == nil)
        let rejected = try? await ModelImport.inspect(folder)
        precondition(rejected == nil)
        print("Neutrino: base, optional Draft, corruption, symlink and disk reserve passed")
    }

    static func checkQwenDownloadBudget() throws {
        let reserve: Int64 = 2 << 30
        let prefix: Int64 = 16 << 30
        let partial = Mirai.assets.first { $0.name == "speculator/model.safetensors" }!.size
        for saved in [0, prefix + partial, Mirai.assets.filter(\.resumable).reduce(0, { $0 + $1.size })] {
            let threshold = Mirai.total - saved + reserve
            do {
                _ = try InklingSource.DownloadBudget(assets: Mirai.assets, saved: saved, free: threshold)
                preconditionFailure("Accepted Qwen4 without disk headroom")
            } catch InklingSource.Failure.space {}
            let plan = try InklingSource.DownloadBudget(assets: Mirai.assets, saved: saved, free: threshold + 1)
            precondition(plan.progress(plan.saved) == Double(saved) / Double(Mirai.total))
            precondition(plan.progress(Mirai.total - 1) < 1 && plan.progress(Mirai.total) == 1)
        }
        do {
            _ = try InklingSource.DownloadBudget(assets: Mirai.assets, saved: 0, free: InklingSource.total + reserve + 1)
            preconditionFailure("Accepted the smaller legacy budget for Qwen4")
        } catch InklingSource.Failure.space {}
        print("Qwen4 download: fresh, resumed, metadata only, disk reserve and progress passed")
    }

    static func checkResume(_ tmp: URL, name: String = "tiny.gguf") async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WeightProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let asset = InklingSource.Asset(name: name, size: 6,
            hash: "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03")
        let partial = WeightTransfer.path(tmp, asset)
        func fetch(_ route: String, retries: Int = 0) async throws {
            let saved = try WeightTransfer.snapshot(partial, size: asset.size)
            try await WeightTransfer.fetch(session: session, url: URL(string: "https://example.invalid/" + route)!,
                                           asset: asset, partial: partial, snapshot: saved, retries: retries) { _ in }
        }
        do { try await fetch("interrupted"); preconditionFailure("accepted interrupted transfer") }
        catch let error as URLError { precondition(error.code == .networkConnectionLost) }
        let empty = try WeightTransfer.saved(partial, size: asset.size)
        precondition(empty == 0)
        do { try await fetch("truncated"); preconditionFailure("accepted truncated body") }
        catch let error as URLError { precondition(error.code == .networkConnectionLost) }
        let prefix = try Data(contentsOf: partial)
        precondition(prefix == Data("hel".utf8))
        let offline = URL(string: "https://example.invalid/must-not-fetch")!
        let budgeted = try WeightTransfer.snapshot(partial, size: asset.size)
        for replacement in [Data("h".utf8), Data("hell".utf8), nil] {
            if let replacement { try replacement.write(to: partial) }
            else { try FileManager.default.removeItem(at: partial) }
            do {
                try await WeightTransfer.fetch(session: session, url: offline, asset: asset, partial: partial,
                                               snapshot: budgeted) { _ in fatalError("Reported stale progress") }
                fatalError("Accepted stale download budget")
            } catch InklingSource.Failure.integrity {}
            precondition((try? Data(contentsOf: partial)) == replacement)
        }
        try prefix.write(to: partial, options: .withoutOverwriting)
        print("Weights: stale budget rejected before progress or network after shrink, growth and removal")
        let interrupted = URL(string: "https://example.invalid/interrupted-range")!
        for length in [1, 4, 3] {
            let displaced = tmp.appendingPathComponent("displaced")
            do {
                try await WeightTransfer.fetch(session: session, url: interrupted, asset: asset, partial: partial,
                                               snapshot: WeightTransfer.snapshot(partial, size: asset.size), retries: 1) { offset in
                    precondition(offset == budgeted?.size && !FileManager.default.fileExists(atPath: displaced.path))
                    if length == 3 {
                        try! FileManager.default.moveItem(at: partial, to: displaced)
                        try! prefix.write(to: partial, options: .withoutOverwriting)
                    } else {
                        precondition(truncate(partial.path, off_t(length)) == 0)
                    }
                }
                fatalError("Retried a changed partial")
            } catch InklingSource.Failure.integrity {}
            let expected = (prefix + Data([0])).prefix(length)
            precondition((try? Data(contentsOf: partial)) == expected)
            if length == 3 {
                precondition((try? Data(contentsOf: displaced)) == prefix)
                try FileManager.default.removeItem(at: displaced)
            }
            try prefix.write(to: partial)
        }
        print("Weights: automatic retry refused after shrink, growth and same-size replacement")
        for route in ["wrong-range", "ignored-range", "too-long"] {
            do { try await fetch(route); preconditionFailure("accepted invalid response") }
            catch is InklingSource.Failure {}
            let bytes = try Data(contentsOf: partial)
            precondition(bytes == Data("hel".utf8))
        }
        try await fetch("resume")
        try await fetch("must-not-fetch")
        let data = try Data(contentsOf: partial)
        precondition(data == Data("hello\n".utf8))
        try Data("bad".utf8).write(to: partial)
        do { try await fetch("resume"); preconditionFailure("accepted invalid SHA-256") }
        catch InklingSource.Failure.integrity {}
        let saved = try WeightTransfer.saved(partial, size: asset.size)
        precondition(saved == 0)
        try await fetch("auto-resume", retries: 1)
        let resumed = try Data(contentsOf: partial)
        precondition(resumed == data)
        try WeightTransfer.discard(tmp, asset: asset)
        try await fetch("full")
        let link = tmp.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: partial)
        precondition((try? WeightTransfer.saved(link, size: asset.size)) == nil)
        let writer = open(partial.path, O_WRONLY | O_NONBLOCK | O_EXLOCK)
        precondition(writer >= 0)
        do { try WeightTransfer.discard(tmp, asset: asset); preconditionFailure("deleted active download") }
        catch InklingSource.Failure.integrity {}
        close(writer)
        let preserved = try Data(contentsOf: partial)
        precondition(preserved == data)
        let staged = tmp.appendingPathComponent("staged")
        let original = tmp.appendingPathComponent("original")
        for hardLink in [false, true] {
            do {
                try await WeightTransfer.fetch(session: session, url: offline, asset: asset, partial: partial,
                                               snapshot: WeightTransfer.snapshot(partial, size: asset.size), destination: staged) { _ in
                    if hardLink {
                        try! FileManager.default.linkItem(at: partial, to: original)
                    } else {
                        try! FileManager.default.moveItem(at: partial, to: original)
                        try! data.write(to: partial, options: .withoutOverwriting)
                    }
                }
                fatalError("Accepted replaced or shared weight")
            } catch InklingSource.Failure.integrity {}
            precondition(!FileManager.default.fileExists(atPath: staged.path))
            for url in [partial, original] { precondition((try? Data(contentsOf: url)) == data) }
            try FileManager.default.removeItem(at: original)
        }
        try await WeightTransfer.fetch(session: session, url: offline, asset: asset, partial: partial,
                                       snapshot: WeightTransfer.snapshot(partial, size: asset.size), destination: staged) { _ in }
        precondition((try? Data(contentsOf: staged)) == data && !FileManager.default.fileExists(atPath: partial.path))
        try FileManager.default.moveItem(at: staged, to: partial)
        print("Weights: replacement and hard link rejected, locked staging retry passed")
        try WeightTransfer.discard(tmp, asset: asset)
        precondition(!FileManager.default.fileExists(atPath: partial.path))
        let unrelated = tmp.appendingPathComponent("unrelated")
        try data.write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: partial, withDestinationURL: unrelated)
        do { try WeightTransfer.discard(tmp, asset: asset); preconditionFailure("deleted symlink") }
        catch InklingSource.Failure.integrity {}
        let untouched = try Data(contentsOf: unrelated)
        precondition(untouched == data)
        print("Range resume, length, SHA-256, full download, reuse and link checks passed")
    }
}

private final class WeightProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let route = url.lastPathComponent
        precondition(route != "must-not-fetch")
        let range = request.value(forHTTPHeaderField: "Range")
        let initial = route == "auto-resume" && range == nil
        precondition(initial || ["full", "interrupted", "truncated"].contains(route) ? range == nil : range == "bytes=3-")
        if route == "interrupted" || route == "interrupted-range" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if route == "truncated" || initial {
            // A transport error may discard queued data before URLSession delivers it.
            // End an unknown-length response normally to exercise the size check
            // after the delegate has actually written the prefix.
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("hel".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let full = route == "full" || route == "ignored-range"
        let bytes = Data((full ? "hello\n" : "lo\n").utf8)
        var headers = ["Content-Length": route == "too-long" ? "4" : String(bytes.count)]
        if !full { headers["Content-Range"] = route == "wrong-range" ? "bytes 2-4/6" : "bytes 3-5/6" }
        let response = HTTPURLResponse(url: url, statusCode: full ? 200 : 206, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

import SwiftUI
import CryptoKit

@MainActor let fox = NSImage(size: NSSize(width: 20, height: 20))

@main
enum WorkspaceSmoke {
    // A complete partial exercises verification and promotion without network
    // access. Never execute the synthetic model or send the user's draft.
    @MainActor static func checkLibraryDownload(_ runtime: Runtime) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = Catalog()
        catalog.chatRuntime = runtime
        catalog.useEmptyLibrary(root, available: 16 * gib)
        runtime.draft = "Unsent"
        defer { runtime.draft = "" }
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
            precondition(catalog.preparingRuntime)
            if changeSelection { catalog.useGGUFFixture() }
            let deadline = Date().addingTimeInterval(10)
            while catalog.progress != nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            precondition(catalog.progress == nil && catalog.downloadError.isEmpty, catalog.downloadError)
            precondition(catalog.libraryOpen == changeSelection)
            precondition(catalog.gguf?.smartQwen == changeSelection)
            if !changeSelection {
                precondition(catalog.gguf?.id == variant.installed(in: catalog.ggufs)?.id)
                precondition(runtime.canSubmit(catalog))
            }
            precondition(runtime.draft == "Unsent" && runtime.child == nil)
        }
        print("Library: verified GGUF ready for first message; later selection preserved")
    }

    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let runtime = Runtime()
        if GGUFModel.executable != nil {
            try checkLibraryDownload(runtime)
        }
        let catalog = Catalog()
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
            host.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            host.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            precondition(window.isVisible && window.frame == frame,
                         "Step \(line): expected \(frame), got \(window.frame); visible \(window.isVisible)")
            precondition(runtime.draft == draft && runtime.child == nil && !runtime.asking)
            precondition(catalog.progress == nil && window.attachedSheet == nil)
        }
        check()
        precondition(runtime.apiModel == nil && runtime.terminalExample == nil)
        runtime.keepForClients()
        precondition(!runtime.servingClients)
        for page in [Page.preferences, .status, .network, .models, .chat] {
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
        if ProcessInfo.processInfo.environment["ZUN_WORKSPACE_SNAPSHOTS"] == "1" {
            let folder = URL(fileURLWithPath: "target/workspace-images", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            func capture(_ name: String, expectedRoot: URL? = nil, progress: Double? = nil) throws {
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                precondition(runtime.child == nil && !runtime.asking && !runtime.storesHistory && catalog.root == expectedRoot)
                precondition(catalog.progress == progress && !catalog.busy)
                let view = host.view
                view.layoutSubtreeIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = bitmap.representation(using: .png, properties: [:])!
                try data.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
            }
            runtime.draft = ""
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: empty) }
            catalog.useEmptyLibrary(empty, available: 18 * gib)
            precondition(catalog.workspaceEstimate?.options.first?.fits == true)
            try capture("first-launch-dark", expectedRoot: empty)
            catalog.simulateFirstDownload(true)
            try capture("first-download-dark", expectedRoot: empty, progress: 0.42)
            catalog.simulateFirstDownload(false)
            catalog.useWorkspaceFixture()
            try capture("compact-dark")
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
            try capture("download-dark")
            precondition(!catalog.openSearch && catalog.progress == nil)
            catalog.libraryOpen = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(window.frame == frame && runtime.draft.isEmpty)
            window.setContentSize(NSSize(width: 1160, height: 760))
            window.appearance = NSAppearance(named: .aqua)
            catalog.useEmptyLibrary(empty, available: 4 * gib)
            precondition(catalog.workspaceEstimate?.options.contains(where: \.fits) == false)
            try capture("low-memory-light", expectedRoot: empty)
            let contents = try FileManager.default.contentsOfDirectory(atPath: empty.path)
            precondition(contents.isEmpty)
            catalog.useWorkspaceFixture()
            catalog.libraryOpen = true
            try capture("library-light")
            catalog.libraryOpen = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            catalog.openSearch = true
            catalog.libraryOpen = true
            try capture("download-light")
            catalog.libraryOpen = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            route.page = .preferences
            try capture("settings-light")
            route.page = .about
            try capture("updates-light")
            route.page = .chat
            try capture("chat-light")
            runtime.messages = [
                Message(role: "user", content: "Как вывести приветствие на Swift?"),
                Message(role: "assistant", content: "Используйте функцию `print`:\n```swift\nprint(\"Привет, ZUN!\")\n```")
            ]
            window.appearance = NSAppearance(named: .darkAqua)
            var example = ChatRecord(messages: [Message(role: "user", content: "Тестовый вопрос")])
            example.rename("Идеи для проекта")
            example.togglePin()
            runtime.history = [ChatRecord(messages: [Message(role: "user", content: "Пример кода на Swift")]), example]
            try capture("conversation-dark")
            catalog.useGGUFFixture()
            precondition(catalog.gguf?.smartQwen == true)
            try capture("gguf-performance-dark")
            guard let gguf = catalog.gguf else { fatalError("Missing GGUF fixture") }
            runtime.chooseContext(nil, for: gguf)
            runtime.chooseCache(.medium, for: gguf)
            window.setContentSize(NSSize(width: 820, height: 540))
            catalog.previewProfile = true
            try capture("gguf-auto-compact")
        }
        #endif
        window.orderOut(nil)
        print("Workspace: settings, monitoring, library, workshop and search preserved frame and draft")
    }
}

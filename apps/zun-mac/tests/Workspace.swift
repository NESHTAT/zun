import SwiftUI

@MainActor let fox = NSImage(size: NSSize(width: 20, height: 20))

@main
enum WorkspaceSmoke {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let runtime = Runtime()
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
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(window.isVisible && window.frame == frame,
                         "Step \(line): expected \(frame), got \(window.frame); visible \(window.isVisible)")
            precondition(runtime.draft == draft && runtime.child == nil && !runtime.asking)
            precondition(catalog.progress == nil && window.attachedSheet == nil)
        }
        check()
        for page in [Page.preferences, .status, .models, .chat] {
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
            func capture(_ name: String) throws {
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                precondition(runtime.child == nil && !runtime.asking && !runtime.storesHistory && catalog.root == nil)
                let view = host.view
                view.layoutSubtreeIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = bitmap.representation(using: .png, properties: [:])!
                try data.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
            }
            catalog.useWorkspaceFixture()
            runtime.draft = ""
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
            route.page = .chat
            try capture("chat-light")
            runtime.messages = [
                Message(role: "user", content: "Как вывести приветствие на Swift?"),
                Message(role: "assistant", content: "Используйте функцию `print`:\n```swift\nprint(\"Привет, ZUN!\")\n```")
            ]
            window.appearance = NSAppearance(named: .darkAqua)
            try capture("conversation-dark")
        }
        #endif
        window.orderOut(nil)
        print("Workspace: settings, monitoring, library, workshop and search preserved frame and draft")
    }
}

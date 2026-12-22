import SwiftUI

@MainActor let fox = NSImage(size: NSSize(width: 20, height: 20))

@main
enum WorkspaceSmoke {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let runtime = Runtime()
        let catalog = Catalog()
        let route = Route()
        let chat = ChatWindow(catalog: catalog, runtime: runtime, route: route) { route.page = $0 }
        let window = NSWindow(contentViewController: NSHostingController(rootView: chat))
        window.setContentSize(NSSize(width: 1000, height: 720))
        window.orderFront(nil)
        let draft = "Unsent · Черновик"
        runtime.draft = draft
        precondition(route.page == .chat)
        var frame = window.frame
        func check() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            precondition(window.isVisible && window.frame == frame)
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
        window.orderOut(nil)
        print("Workspace: settings, monitoring, library, workshop and search preserved frame and draft")
    }
}

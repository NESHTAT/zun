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
        let frame = window.frame
        func check() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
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
        window.orderOut(nil)
        print("Workspace: settings, status, models and library preserved frame and draft")
    }
}

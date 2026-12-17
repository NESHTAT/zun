import SwiftUI

final class StudioDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct Studio: App {
    @NSApplicationDelegateAdaptor(StudioDelegate.self) private var delegate
    @StateObject private var catalog = Catalog()

    var body: some Scene {
        Window("ZUN Studio", id: "studio") {
            StudioWindow(catalog: catalog)
                .frame(minWidth: 820, minHeight: 560)
                .onAppear {
                    if catalog.root == nil && !catalog.busy { catalog.refresh() }
                }
        }
        .defaultSize(width: 940, height: 630)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            Panel(catalog: catalog)
        } label: {
            Image(nsImage: fox).accessibilityLabel("ZUN Studio")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
let fox: NSImage = {
    let image = Bundle.main.url(forResource: "Fox", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) } ?? NSImage(systemSymbolName: "cube", accessibilityDescription: nil)!
    image.size = NSSize(width: 20, height: 20)
    image.isTemplate = true
    return image
}()

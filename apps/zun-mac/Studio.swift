import SwiftUI

@MainActor
let fox: NSImage = {
    let image = Bundle.main.url(forResource: "Fox", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) } ?? NSImage(systemSymbolName: "cube", accessibilityDescription: nil)!
    image.size = NSSize(width: 20, height: 20)
    image.isTemplate = true
    return image
}()

@main
@MainActor
final class Studio: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let catalog = Catalog()
    private let runtime = Runtime()
    private lazy var web = WebChat(runtime: runtime, catalog: catalog)
    private let route = Route()
    private let menu = NSMenu()
    private let system = NSMenu()
    private let service = NSMenu()
    private var item: NSStatusItem!
    private var window: NSWindow!
    private var chatWindow: NSWindow!

    static func main() {
        let app = NSApplication.shared
        let delegate = Studio()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let view = SettingsWindow(catalog: catalog, runtime: runtime, route: route) { [weak self] in self?.chat() }
        window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "ZUN Studio"
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 978, height: 680))
        window.center()
        window.setFrameAutosaveName("StudioSettings")
        let conversation = ChatWindow(catalog: catalog, runtime: runtime) { [weak self] page in self?.show(page) }
        chatWindow = NSWindow(contentViewController: NSHostingController(rootView: conversation))
        chatWindow.title = text("ZUN Chat", "Чат с ZUN")
        chatWindow.titleVisibility = .hidden
        chatWindow.titlebarAppearsTransparent = true
        chatWindow.styleMask.insert(.fullSizeContentView)
        chatWindow.isReleasedWhenClosed = false
        chatWindow.delegate = self
        chatWindow.setContentSize(NSSize(width: 1160, height: 760))
        chatWindow.center()
        chatWindow.setFrameAutosaveName("StudioChat")
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = fox
        item.button?.toolTip = "ZUN Studio"
        menu.minimumWidth = 264
        for list in [menu, system, service] {
            list.delegate = self
            list.autoenablesItems = false
        }
        item.menu = menu
        installCommands()
        catalog.refresh()
        chat()
    }

    private func installCommands() {
        let main = NSMenu()
        let app = NSMenu()
        main.addItem(withTitle: "ZUN Studio", action: nil, keyEquivalent: "").submenu = app
        app.addItem(withTitle: text("Settings…", "Настройки…"), action: #selector(settings), keyEquivalent: ",").target = self
        app.addItem(withTitle: text("Close", "Закрыть"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        app.addItem(withTitle: text("Quit ZUN", "Выйти из ZUN"), action: #selector(quit), keyEquivalent: "q").target = self
        let edit = NSMenu(title: text("Edit", "Правка"))
        main.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        for (name, action, key) in [(text("Cut", "Вырезать"), "cut:", "x"), (text("Copy", "Копировать"), "copy:", "c"),
                                    (text("Paste", "Вставить"), "paste:", "v"), (text("Select all", "Выбрать всё"), "selectAll:", "a")] {
            edit.addItem(withTitle: name, action: Selector(action), keyEquivalent: key)
        }
        NSApp.mainMenu = main
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        chat()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        route.visible = window.occlusionState.contains(.visible)
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === window { route.visible = false }
        else if runtime.local != nil { runtime.stop() }
    }
    func applicationWillTerminate(_ notification: Notification) { web.stop(); runtime.stop() }

    private func show(_ page: Page) {
        route.search = ""
        route.page = page
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func menuNeedsUpdate(_ list: NSMenu) {
        guard list === menu else { return }
        menu.removeAllItems()
        let header = NSMenuItem()
        let status = NSHostingView(rootView: MenuIdentity(runtime: runtime, catalog: catalog))
        status.frame.size = status.fittingSize
        header.view = status
        menu.addItem(header)
        menu.addItem(.separator())
        add(text("Open chat", "Открыть чат"), #selector(chat), icon: "bubble.left")
        add(text("Chat in browser", "Чат в браузере"), #selector(browser), icon: "safari")
        if web.running {
            add(text("Disable web access", "Отключить веб-доступ"), #selector(disableWeb), icon: "network.slash")
        }
        menu.addItem(.separator())
        if runtime.child != nil {
            add(runtime.stopTitle, #selector(toggle), icon: "stop.circle").isEnabled = runtime.status.state != "stopping"
        } else if runtime.helper == nil && catalog.gguf == nil && !catalog.mlx {
            add(text("Connect runtime…", "Подключить движок…"), #selector(server), icon: "point.3.connected.trianglepath.dotted")
        } else {
            add(text("Start server", "Запустить сервер"), #selector(toggle), icon: "play.circle").isEnabled = runtime.canStart(catalog)
        }
        let models = NSMenu()
        models.autoenablesItems = false
        let selectable = runtime.child == nil && !catalog.busy && catalog.progress == nil
        for file in catalog.ggufs {
            let entry = models.addItem(withTitle: file.title, action: #selector(selectGGUF(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = file.id
            entry.toolTip = file.file.deletingLastPathComponent().lastPathComponent
            entry.isEnabled = selectable
            entry.state = catalog.gguf?.id == file.id ? .on : .off
        }
        if !catalog.ggufs.isEmpty && !catalog.models.isEmpty { models.addItem(.separator()) }
        for model in catalog.models {
            let entry = models.addItem(withTitle: model.name, action: #selector(selectModel(_:)), keyEquivalent: "")
            entry.target = self
            entry.isEnabled = selectable
            entry.state = catalog.gguf == nil && catalog.selection == model.name ? .on : .off
        }
        models.addItem(.separator())
        models.addItem(withTitle: text("Manage models…", "Управление моделями…"), action: #selector(library), keyEquivalent: "").target = self
        add(text("Models", "Модели"), nil, icon: "cube").submenu = models
        add(text("Server settings…", "Настройки сервера…"), #selector(server), icon: "server.rack")
        menu.addItem(.separator())
        for list in [system, service] where list.items.isEmpty {
            list.addItem(withTitle: "…", action: nil, keyEquivalent: "")
        }
        add(text("System", "Система"), nil, icon: "waveform.path.ecg").submenu = system
        add(text("Usage", "Статистика"), nil, icon: "chart.bar").submenu = service
        menu.addItem(.separator())
        add(text("Settings…", "Настройки…"), #selector(settings), ",", icon: "gearshape")
        add(text("About ZUN", "О приложении ZUN"), #selector(about), icon: "info.circle")
        add(text("Quit ZUN", "Выйти из ZUN"), #selector(quit), "q", icon: "power")
    }

    func menuWillOpen(_ list: NSMenu) {
        if list === system {
            attach(SystemStats(), to: list, height: 536)
        } else if list === service {
            attach(ServiceSummary(runtime: runtime), to: list, height: 235)
        }
    }

    private func attach<V: View>(_ view: V, to list: NSMenu, height: CGFloat) {
        list.removeAllItems()
        let host = NSHostingView(rootView: view.padding(14).frame(width: 292, height: height))
        host.frame.size = host.fittingSize
        let row = NSMenuItem()
        row.view = host
        list.addItem(row)
    }

    func menuDidClose(_ list: NSMenu) {
        if list !== menu { list.removeAllItems() }
    }

    @discardableResult
    private func add(_ name: String, _ action: Selector?, _ key: String = "", icon: String) -> NSMenuItem {
        let entry = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
        entry.target = self
        entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        return entry
    }

    @objc private func toggle() {
        if runtime.child == nil { runtime.start(catalog); show(.status) } else { runtime.stop() }
    }
    @objc private func selectModel(_ sender: NSMenuItem) {
        guard runtime.child == nil, !catalog.busy, catalog.progress == nil else { return }
        catalog.select(sender.title)
        if catalog.mlx { chat() } else { show(.server) }
    }
    @objc private func selectGGUF(_ sender: NSMenuItem) {
        guard runtime.child == nil, !catalog.busy, catalog.progress == nil,
              let id = sender.representedObject as? String,
              let file = catalog.ggufs.first(where: { $0.id == id }) else { return }
        catalog.selectGGUF(file)
        chat()
    }
    @objc private func settings() { show(.status) }
    @objc private func browser() { web.open() }
    @objc private func disableWeb() { web.stop() }
    @objc private func server() { show(.server) }
    @objc private func chat() {
        if chatWindow.isMiniaturized { chatWindow.deminiaturize(nil) }
        chatWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func library() { show(.models) }
    @objc private func about() { NSApp.orderFrontStandardAboutPanel(nil) }
    @objc private func quit() { NSApp.terminate(nil) }
}

struct MenuIdentity: View {
    @ObservedObject var runtime: Runtime
    @ObservedObject var catalog: Catalog

    var body: some View {
        HStack(spacing: 11) {
            Image(nsImage: fox).resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text("ZUN Studio").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 6) {
                    Circle().fill(runtime.asking ? Color.orange : runtime.child != nil ? .green : .secondary)
                        .frame(width: 6, height: 6)
                    Text(runtime.asking ? text("Working", "В работе") :
                         runtime.child == nil ? text("Idle", "В покое") : runtime.label)
                    if catalog.localModel != nil { Text("·  Inkling Mini") }
                    if catalog.serverMode { Text("·  " + catalog.serverTitle) }
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 16).frame(width: 264, height: 58)
    }
}

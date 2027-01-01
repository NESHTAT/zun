import SwiftUI
import Combine

@MainActor
let ribbonFox = Bundle.main.url(forResource: "mark", withExtension: "svg", subdirectory: "Web")
    .flatMap { NSImage(contentsOf: $0) } ?? NSImage(systemSymbolName: "cube", accessibilityDescription: nil)!

// The status bar uses a cut-out crossing so the two ribbons stay distinct at 20 pt.
@MainActor
let fox: NSImage = {
    let image = Bundle.main.url(forResource: "Fox", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) } ?? (ribbonFox.copy() as! NSImage)
    image.size = NSSize(width: 20, height: 20)
    image.isTemplate = true
    return image
}()

@MainActor
enum MenuFox {
    static let offline = PanelStyle.foxImage(.white)
    static let online = PanelStyle.foxImage(NSColor(srgbRed: 1, green: 90.0 / 255, blue: 0, alpha: 1))

    struct Indicator: Equatable {
        let port: Int?
        let detail: String
        var label: String {
            (port.map { "ZUN · API :\($0) · " } ?? "ZUN · ") + detail
        }
    }

    static func indicator(health: WorkspaceChat.Health?, local: RuntimeStatus,
                          ready: Bool, asking: Bool, fallback: String) -> Indicator {
        let generating = text("Generating", "Генерация")
        let loaded = text("Model in memory", "Модель в памяти")
        if ready && local.port == 8003 {
            return Indicator(port: 8003, detail: asking ? generating : loaded)
        }
        if let health, health.online, health.service == "zun-workspace" {
            let detail = health.busy
                ? (health.ready ? generating : text("Loading model", "Загрузка модели"))
                : (health.ready ? loaded : text("Model on demand", "Модель по запросу"))
            return Indicator(port: 8001, detail: detail)
        }
        // A ready in-process MLX session does not expose a server.
        return Indicator(port: nil, detail: ready ? "MLX · " + (asking ? generating : loaded) : fallback)
    }

}

@MainActor
enum DockVisibility {
    static let key = "showZUNInDock"

    @discardableResult
    static func apply(_ visible: Bool) -> Bool {
        let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        if NSApp.activationPolicy() == policy { return true }
        let window = NSApp.keyWindow
        guard NSApp.setActivationPolicy(policy) else { return false }
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }
}

#if !ZUN_WORKSPACE_TEST
@main
#endif
@MainActor
final class Studio: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, NSPopoverDelegate {
    private let catalog = Catalog()
    private let runtime = Runtime()
    private let workspaceChat = WorkspaceChat.shared
    private lazy var web = WebChat(runtime: runtime, catalog: catalog)
    private let route = Route()
    private let menu = NSMenu()
    private let panel = NSPopover()
    private let system = NSMenu()
    private let service = NSMenu()
    private var item: NSStatusItem!
    private var indicator: AnyCancellable?
    private var workspaceHealth: WorkspaceChat.Health?
    private var displayedIndicator: MenuFox.Indicator?

    private func refreshIndicator() {
        let state = MenuFox.indicator(health: workspaceHealth, local: runtime.status,
                                     ready: runtime.ready, asking: runtime.asking, fallback: runtime.label)
        guard state != displayedIndicator, let button = item.button else { return }
        displayedIndicator = state
        let icon = state.port == nil ? MenuFox.offline : MenuFox.online
        if button.image !== icon { button.image = icon }
        button.toolTip = state.label + "\n" + text("Right-click for all commands", "Все команды по правому клику")
        button.setAccessibilityLabel(state.label)
    }
    private var window: NSWindow?
    private var quick: QuickPanel?
    private var updateWindow: NSPanel?
    private var updates: Task<Void, Never>?
    private var checksEnabled: Bool { !UserDefaults.standard.bool(forKey: "disableReleaseChecks") }

    static func main() {
        let app = NSApplication.shared
        let delegate = Studio()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        catalog.chatRuntime = runtime
        web.navigate = { [weak self] page in self?.show(page) }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = MenuFox.offline
        item.button?.toolTip = text("ZUN · Right-click for all commands",
                                    "ZUN · Все команды по правому клику")
        item.button?.setAccessibilityLabel("ZUN")
        item.button?.target = self
        item.button?.action = #selector(statusClick(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        if UserDefaults.standard.object(forKey: DockVisibility.key) as? Bool == false,
           item.button == nil || !DockVisibility.apply(false) {
            UserDefaults.standard.removeObject(forKey: DockVisibility.key)
        }
        panel.behavior = .transient
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.animates = false
        menu.minimumWidth = 264
        for list in [menu, system, service] {
            list.delegate = self
            list.autoenablesItems = false
        }
        installCommands()
        QuickShortcut.shared.install { [weak self] in self?.toggleQuick() }
        if UserDefaults.standard.bool(forKey: "saveLocalChats") { runtime.storeHistory(true) }
        catalog.refresh()
        indicator = runtime.$status.combineLatest(runtime.$asking)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshIndicator() }
        if hasWorkspace {
            workspaceChat.presentChat = { [weak self] in
                guard let self, self.runtime.child == nil else { return }
                self.catalog.optimized = true
                self.show(.chat)
            }
            workspaceChat.presentBrowser = { [weak self] in self?.web.open() }
            workspaceChat.presentDashboard = { [weak self] in self?.show(.workspace) }
            catalog.optimized = true
            workspaceChat.open(serverOnly: true)
            Task { [weak self] in
                var lastBrowserRequest: String?
                while let self, !Task.isCancelled {
                    let health = await self.workspaceChat.health()
                    if health == nil { self.workspaceChat.recoverExitedServer() }
                    if let request = health?.openBrowser, request != lastBrowserRequest,
                       self.workspaceChat.acceptsBrowserRequest(request) {
                        lastBrowserRequest = request
                        self.web.open()
                    }
                    self.workspaceHealth = health
                    self.refreshIndicator()
                    if health != nil { await self.web.refreshProfile() }
                    try? await Task.sleep(for:.seconds(2))
                }
            }
        }
        UpdateTransfer.shared.offer = { [weak self] in self?.showUpdate($0) }
        UpdateTransfer.shared.beforeRestart = { [weak self] in
            guard let self, !self.workspaceChat.blocksRestart else {
                return text("Turn off the local API in the fox menu first.",
                            "Сначала выключите локальный API в меню лисёнка.")
            }
            guard runtime.child == nil, !runtime.asking, runtime.pendingQuestion == nil,
                  catalog.progress == nil, !web.running else {
                return text("Finish downloads, stop the model and close browser access first.",
                            "Дождитесь загрузки, остановите модель и отключите доступ из браузера.")
            }
            guard !runtime.hasDraft else {
                return text("Send or clear the draft in Chat or Quick before restarting.",
                            "Перед перезапуском отправьте или уберите черновик в чате или быстром окне.")
            }
            guard !route.document.changed, route.document.versions.isEmpty else {
                return text("Save your work, then choose New in Canvas to clear temporary versions before restarting.",
                            "Сохраните работу и выберите «Новый» в Canvas, чтобы убрать временные версии перед перезапуском.")
            }
            guard !runtime.hasUnfinishedChat, window?.attachedSheet == nil else {
                return text("Save your chats and finish editing before restarting.",
                            "Сохраните чаты и завершите редактирование перед перезапуском.")
            }
            return nil
        }
        UpdateTransfer.shared.preferencesChanged = { [weak self] in self?.scheduleUpdates() }
        scheduleUpdates()
    }

    @objc private func toggleUpdates() {
        UserDefaults.standard.set(checksEnabled, forKey: "disableReleaseChecks")
        scheduleUpdates()
    }

    private func scheduleUpdates() {
        updates?.cancel()
        let transfer = UpdateTransfer.shared
        guard checksEnabled || UserDefaults.standard.string(forKey: "verifiedZUNFolder") != nil else {
            if transfer.percent == nil && transfer.archive == nil {
                transfer.forget()
                updateWindow?.close()
            }
            return
        }
        guard let info = Bundle.main.infoDictionary?["CFBundleGetInfoString"] as? String,
              let current = StudioUpdate.currentTag(info) else { return }
        if transfer.release == nil, let cached = UserDefaults.standard.data(forKey: "pendingZUNRelease"),
           let release = try? StudioUpdate.newest(cached, current: current,
                                                 skipped: UserDefaults.standard.string(forKey: "skippedRelease")) {
            transfer.remember(release)
        }
        guard checksEnabled else { return }
        updates = Task { [weak self] in
            let defaults = UserDefaults.standard
            while !Task.isCancelled {
                let last = defaults.object(forKey: "lastReleaseCheck") as? Date
                let age = last.map { Date().timeIntervalSince($0) } ?? .infinity
                if age >= 0, age < 86400 {
                    try? await Task.sleep(for: .seconds(86400 - age))
                    continue
                }
                do {
                    let (data, source) = try await StudioUpdate.fetch()
                    try Task.checkCancellation()
                    let release = try StudioUpdate.newest(data, current: current,
                                                         skipped: defaults.string(forKey: "skippedRelease"))
                    transfer.checked(source)
                    guard transfer.percent == nil, !transfer.checking,
                          self?.updateWindow?.isVisible != true else { continue }
                    if transfer.archive != nil && release == nil { continue }
                    if let release { transfer.remember(release) } else { transfer.forget() }
                } catch {
                    if Task.isCancelled { return }
                    try? await Task.sleep(for: .seconds(3600))
                }
            }
        }
    }

    private func showUpdate(_ release: StudioUpdate) {
        guard release.download != nil else { return }
        if updateWindow?.isVisible == true, UpdateTransfer.shared.release?.tag_name == release.tag_name {
            updateWindow?.makeKeyAndOrderFront(nil)
            return
        }
        updateWindow?.close()
        UpdateTransfer.shared.remember(release)
        let notice = UpdateNotice(release: release, download: {
            UpdateTransfer.shared.start(release, restart: true)
        }, later: { [weak self] in self?.updateWindow?.close() }, skip: { [weak self] in
            UserDefaults.standard.set(release.tag_name, forKey: "skippedRelease")
            UpdateTransfer.shared.forget()
            self?.updateWindow?.close()
        })
        let host = NSHostingController(rootView: notice)
        host.sizingOptions = [.preferredContentSize]
        let panel = NSPanel(contentViewController: host)
        panel.delegate = self
        panel.title = "ZUN"
        panel.isReleasedWhenClosed = false
        panel.styleMask = [.titled, .closable]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.hidesOnDeactivate = false
        panel.setContentSize(host.view.fittingSize)
        panel.center()
        updateWindow = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func statusClick(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            allCommands()
            return
        }
        if panel.isShown { panel.close(); return }
        if hasWorkspace && catalog.optimized && runtime.child == nil {
            let view = WorkspaceMenu(chat: workspaceChat) { [weak self] action in
                self?.performPanelAction(action)
            }
            presentPanel(view, sender)
            return
        }
        let view = StudioPanel(runtime: runtime, catalog: catalog, web: web) { [weak self] action in
            self?.performPanelAction(action)
        }
        presentPanel(view, sender)
    }

    private func presentPanel<V: View>(_ view: V, _ sender: NSStatusBarButton) {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.contentSize = host.view.fittingSize
        panel.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        panel.delegate = self
        host.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        if !panel.isShown { panel.contentViewController = nil }
    }

    private func allCommands() {
        panel.close()
        guard let button = item.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.maxY), in: button)
    }

    private func performPanelAction(_ action: StudioPanel.Action) {
        switch action {
        case .start:
            guard catalog.serverMode, runtime.canStart(catalog) else { return }
            runtime.start(catalog)
            return
        case .stop:
            if runtime.child != nil && runtime.status.state != "stopping" { runtime.stop() }
            return
        default: panel.close()
        }
        switch action {
        case .chat: chat()
        case .workspace: workspace()
        case .browser: browser()
        case .disableWeb: disableWeb()
        case .library: library()
        case .server: server()
        case .settings: settings()
        case .more: allCommands()
        case .quit: quit()
        case .start, .stop: break
        }
    }

    @objc private func toggleQuick() {
        if let quick, quick.isVisible { quick.orderOut(nil); return }
        guard window?.attachedSheet == nil, !UpdateTransfer.shared.installing else { return }
        panel.close()
        let popup = quick ?? QuickPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: QuickPanel.compactHeight),
                                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        quick = popup
        popup.isReleasedWhenClosed = false
        popup.isFloatingPanel = true
        popup.level = .floating
        popup.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        popup.backgroundColor = .clear
        popup.isOpaque = false
        popup.hasShadow = true
        let view = QuickChat(catalog: catalog, runtime: runtime, expand: { [weak self] in
            self?.show(.chat)
        }, close: { [weak popup] in popup?.orderOut(nil) }, resize: { [weak popup] height in
            guard let popup, let area = popup.screen?.visibleFrame else { return }
            var frame = popup.frame
            let top = frame.maxY
            frame.size.height = min(height, area.height)
            frame.origin.y = max(area.minY, top - frame.height)
            popup.setFrame(frame, display: true)
        })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        if let area = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame {
            let size = NSSize(width: min(580, area.width), height: min(QuickPanel.compactHeight, area.height))
            popup.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                  width: size.width, height: size.height), display: false)
        }
        popup.contentViewController = host
        popup.makeKeyAndOrderFront(nil)
    }

    private func installCommands() {
        let main = NSMenu()
        let app = NSMenu()
        main.addItem(withTitle: "ZUN", action: nil, keyEquivalent: "").submenu = app
        app.addItem(withTitle: text("Quick chat", "Быстрый чат"), action: #selector(toggleQuick), keyEquivalent: "").target = self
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
        if let window, window.isVisible || window.isMiniaturized { presentWorkspace() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    static func draftQuitAlert(runtime: Runtime, document: LocalDocument) -> NSAlert? {
        guard runtime.hasDraft else { return nil }
        let alert = NSAlert()
        alert.messageText = text("Quit ZUN without saving?", "Выйти из ZUN без сохранения?")
        alert.informativeText = runtime.asking || runtime.pendingQuestion != nil
            ? text("The request will stop. The current question and attachments will be lost.",
                   "Запрос прервётся. Текущий вопрос и вложения будут потеряны.")
            : text("The chat draft and any attachments will be lost.",
                   "Черновик чата и прикреплённые материалы будут потеряны.")
        if document.changed || !document.versions.isEmpty {
            alert.informativeText += "\n\n" + text("Unsaved Canvas edits and temporary versions will also be lost.",
                                                    "Несохранённые правки и временные версии Canvas тоже будут потеряны.")
        }
        let cancel = alert.addButton(withTitle: text("Cancel", "Отмена"))
        cancel.keyEquivalent = "\r"
        let quit = alert.addButton(withTitle: text("Quit without saving", "Выйти без сохранения"))
        quit.hasDestructiveAction = true
        let warning = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 1, green: 0.88, blue: 0.86, alpha: 1)
                : NSColor(srgbRed: 0.32, green: 0.02, blue: 0.01, alpha: 1)
        }
        // AppKit sets the destructive title during layout. Keep the system role and bezel.
        alert.layout()
        cancel.attributedTitle = NSAttributedString(string: cancel.title, attributes: [.foregroundColor: cancelTitleColor])
        quit.attributedTitle = NSAttributedString(string: quit.title, attributes: [.foregroundColor: warning])
        return alert
    }

    private static let cancelTitleColor = NSColor(name: nil) { appearance in
        var title = NSColor.alternateSelectedControlTextColor
        appearance.performAsCurrentDrawingAppearance {
            guard let space = CGColorSpace(name: CGColorSpace.linearSRGB),
                  let rgb = NSColor.controlAccentColor.cgColor.converted(to: space, intent: .relativeColorimetric,
                                                                        options: nil)?.components,
                  rgb.count >= 3 else { return }
            // Choose the higher contrast ratio against the default button's accent.
            let luminance = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
            title = (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) ? .black : .white
        }
        return title
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !UpdateTransfer.shared.installing else { return .terminateCancel }
        if let alert = Self.draftQuitAlert(runtime: runtime, document: route.document) {
            sender.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
        }
        return route.document.confirmDiscard() ? .terminateNow : .terminateCancel
    }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        route.visible = window.occlusionState.contains(.visible)
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === updateWindow {
            UpdateTransfer.shared.postponeRestart()
            return
        }
        guard let window, notification.object as? NSWindow === window else { return }
        route.memoryWait = nil
        route.visible = false
        if runtime.local != nil { runtime.stop() }
    }
    func applicationWillTerminate(_ notification: Notification) {
        QuickShortcut.shared.release()
        workspaceChat.stop(); web.stop(); runtime.stop()
    }

    private func show(_ page: Page) {
        route.projectsOpen = false
        quick?.orderOut(nil)
        panel.close()
        catalog.libraryOpen = false
        route.search = ""
        route.page = page
        presentWorkspace()
    }

    // Building the SwiftUI hierarchy lays it out synchronously, even while hidden.
    private func workspaceForPresentation() -> NSWindow {
        if let window { return window }
        let view = ChatWindow(catalog: catalog, runtime: runtime, route: route) { [weak self] page in self?.show(page) }
        let window = workspaceWindow(NSHostingController(rootView: view))
        window.isRestorable = false
        window.delegate = self
        window.setContentSize(NSSize(width: 1160, height: 760))
        window.center()
        window.setFrameAutosaveName("StudioChat")
        self.window = window
        return window
    }

    private func presentWorkspace() {
        let window = workspaceForPresentation()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func menuNeedsUpdate(_ list: NSMenu) {
        guard list === menu else { return }
        menu.removeAllItems()
        if catalog.optimized && runtime.child == nil {
            add(text("Open chat", "Открыть чат"), #selector(chat), icon: "bubble.left")
            add(text("Chat in browser", "Чат в браузере"), #selector(browser), icon: "safari")
            add(text("Models", "Модели"), #selector(library), icon: "cube")
            add(text("Settings…", "Настройки…"), #selector(settings), ",", icon: "gearshape")
            menu.addItem(.separator())
            if let release = UpdateTransfer.shared.release {
                add(text("Update ZUN…", "Обновить ZUN…"), #selector(openUpdate), icon: "arrow.down.circle")
                    .toolTip = release.version
            }
            add(text("Check for updates daily", "Проверять обновления ежедневно"),
                #selector(toggleUpdates), icon: "arrow.clockwise").state = checksEnabled ? .on : .off
            add(text("About ZUN", "О приложении ZUN"), #selector(about), icon: "info.circle")
            add(text("Quit ZUN", "Выйти из ZUN"), #selector(quit), "q", icon: "power")
            return
        }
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
        } else if runtime.metalHelper(catalog) == nil && catalog.gguf == nil && !catalog.mirai && !catalog.mlx {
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
            entry.isEnabled = selectable && model.missing.isEmpty
            if !model.missing.isEmpty {
                entry.toolTip = text("Missing model files", "Не хватает файлов модели")
            }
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
        add(text("Check for updates daily", "Проверять обновления ежедневно"),
            #selector(toggleUpdates), icon: "arrow.clockwise").state = checksEnabled ? .on : .off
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
    @objc private func openUpdate() {
        if let release = UpdateTransfer.shared.release { showUpdate(release) }
    }
    @objc private func settings() { show(.preferences) }
    @objc private func workspace() {
        // A click during server startup must still open the chat immediately.
        workspaceChat.presentChat?()
        workspaceChat.open(serverOnly: true)
    }
    @objc private func browser() {
        if catalog.optimized { workspaceChat.open(browser: true) } else { web.open() }
    }
    @objc private func disableWeb() { web.stop() }
    @objc private func server() { show(.server) }
    @objc private func chat() {
        if catalog.optimized { workspace() } else { show(.chat) }
    }
    @objc private func library() {
        panel.close()
        route.page = .chat
        catalog.libraryOpen = true
        presentWorkspace()
    }
    @objc private func about() { show(.about) }
    @objc private func quit() { NSApp.terminate(nil) }
}

@MainActor
struct StudioPanel: View {
    enum Action { case chat, workspace, browser, disableWeb, start, stop, library, server, settings, more, quit }
    @ObservedObject private var transfer = UpdateTransfer.shared

    @ObservedObject var runtime: Runtime
    @ObservedObject var catalog: Catalog
    @ObservedObject var web: WebChat
    let action: (Action) -> Void

    private var running: Bool { runtime.child != nil }
    private var model: String {
        if running, let active = runtime.status.model { return active }
        if catalog.localModel != nil { return catalog.localTitle }
        return catalog.gguf?.title ?? catalog.selection ?? text("Choose a model", "Выберите модель")
    }
    private var status: String {
        if catalog.progress != nil { return text("Downloading", "Загрузка") }
        if catalog.completedDownload != nil && !running { return text("Download complete", "Загрузка завершена") }
        if runtime.status.state == "stopping" { return runtime.label }
        if runtime.cooling { return text("Cooling down", "Охлаждение") }
        if runtime.asking { return text("Generating", "Генерация") }
        return running ? runtime.label : text("Idle", "В покое")
    }
    private var needsRuntime: Bool {
        catalog.serverMode && catalog.gguf == nil && !catalog.mirai && !catalog.mlx && runtime.metalHelper(catalog) == nil
    }
    private var issue: String? {
        if !runtime.problem.isEmpty { return runtime.problem }
        guard !running else { return nil }
        if catalog.current?.missing.isEmpty == false {
            return text("Missing model files", "Не хватает файлов модели")
        }
        return catalog.message
    }

    var body: some View {
        VStack(spacing: 11) {
            HStack(spacing: 10) {
                PanelFox()
                Text("ZUN").font(.chat(14, weight: .semibold))
                Text(status).font(.chat(12)).foregroundStyle(PanelStyle.muted).lineLimit(1)
                Spacer(minLength: 0)
                icon("ellipsis", text("All commands", "Все команды"), .more)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Button { action(.library) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "cube").foregroundStyle(PanelStyle.muted)
                        Text(verbatim: model).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(model)
                    .accessibilityLabel(text("Models", "Модели")).accessibilityValue(model)
                if catalog.hasPowerMode {
                    HStack {
                        let tokens = catalog.gguf.map { runtime.context(for: $0, available: estimatedFreeRAM()) }
                        Text(tokens.map { "GGUF · \($0 / 1024)K" } ?? "Metal · \(runtime.miraiWindow.title)")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        PowerModeMenu(runtime: runtime, catalog: catalog)
                    }
                }
                if let issue {
                    Text(verbatim: issue).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).help(issue)
                }
                if runtime.ready && runtime.session.requests > 0 {
                    SessionStrip(totals: runtime.session, peak: runtime.sessionGPUPeak)
                }
                if running {
                    command(runtime.stopTitle, "stop.fill", .stop).disabled(runtime.status.state == "stopping")
                } else if needsRuntime {
                    command(text("Connect runtime…", "Подключить движок…"), "link", .server)
                } else if catalog.serverMode {
                    command(text("Start model", "Запустить модель"), "play.fill", .start)
                        .disabled(!runtime.canStart(catalog))
                } else if issue == nil {
                    Text(catalog.busy ? text("Checking…", "Проверка…") :
                         runtime.canChatLocally(catalog) ? text("Starts with the first question", "Запуск с первым вопросом") :
                         text("Select a model in the library", "Выберите модель в библиотеке"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }.buttonStyle(PanelButton())
            if transfer.release != nil || transfer.percent != nil { UpdateRow() }
            HStack(spacing: 6) {
                command(text("Open chat", "Открыть чат"), "bubble.left", .chat)
                    .buttonStyle(PanelButton(primary: true)).keyboardShortcut("o")
                icon("globe", text("Browser chat", "Чат в браузере"), .browser)
                icon("gearshape", text("Settings", "Настройки"), .settings)
                if web.running {
                    icon("network.slash", text("Disable web access", "Отключить веб-доступ"), .disableWeb)
                }
            }
        }.menuSurface()
    }

    private func command(_ title: String, _ symbol: String, _ command: Action) -> some View {
        Button { action(command) } label: {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity, minHeight: 34)
        }
    }

    private func icon(_ symbol: String, _ title: String, _ command: Action) -> some View {
        Button { action(command) } label: { Image(systemName: symbol).frame(width: 30, height: 30) }
            .buttonStyle(PanelButton()).help(title).accessibilityLabel(title)
    }
}

struct MenuIdentity: View {
    @ObservedObject var runtime: Runtime
    @ObservedObject var catalog: Catalog

    var body: some View {
        HStack(spacing: 11) {
            Image(nsImage: fox).resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text("ZUN").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 6) {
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

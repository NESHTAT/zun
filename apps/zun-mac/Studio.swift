import SwiftUI
import Combine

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
    private let panel = NSPopover()
    private let system = NSMenu()
    private let service = NSMenu()
    private var item: NSStatusItem!
    private var window: NSWindow!
    private var updateWindow: NSPanel?
    private var updates: Task<Void, Never>?
    private var indicator: AnyCancellable?
    private var checksEnabled: Bool { !UserDefaults.standard.bool(forKey: "disableReleaseChecks") }

    static func main() {
        let app = NSApplication.shared
        let delegate = Studio()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        catalog.chatRuntime = runtime
        web.navigate = { [weak self] destination in
            switch destination {
            case .chat: self?.show(.chat)
            case .preferences: self?.show(.preferences)
            case .server: self?.show(.server)
            }
        }
        let view = ChatWindow(catalog: catalog, runtime: runtime, route: route) { [weak self] page in self?.show(page) }
        window = workspaceWindow(NSHostingController(rootView: view))
        window.delegate = self
        window.setContentSize(NSSize(width: 1160, height: 760))
        window.center()
        window.setFrameAutosaveName("StudioChat")
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = fox
        indicator = runtime.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.item.button?.contentTintColor = self.runtime.ready ? .systemOrange : nil
        }
        item.button?.toolTip = text("ZUN · Right-click for all commands",
                                    "ZUN · Все команды по правому клику")
        item.button?.setAccessibilityLabel("ZUN")
        item.button?.target = self
        item.button?.action = #selector(statusClick(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.behavior = .transient
        panel.animates = false
        menu.minimumWidth = 264
        for list in [menu, system, service] {
            list.delegate = self
            list.autoenablesItems = false
        }
        installCommands()
        if UserDefaults.standard.bool(forKey: "saveLocalChats") { runtime.storeHistory(true) }
        Task { [weak self] in
            while self != nil {
                try? await Task.sleep(for: .seconds(15))
                self?.runtime.checkIdle(minutes: UserDefaults.standard.integer(forKey: "studioIdle"))
            }
        }
        catalog.refresh()
        chat()
        UpdateTransfer.shared.offer = { [weak self] in self?.showUpdate($0) }
        UpdateTransfer.shared.beforeRestart = { [weak self] in
            guard let self, runtime.child == nil, !runtime.asking, runtime.pendingQuestion == nil,
                  catalog.progress == nil, !web.running else {
                return text("Finish downloads, stop the model and close browser access first.",
                            "Дождитесь загрузки, остановите модель и отключите доступ из браузера.")
            }
            guard runtime.draft.isEmpty, runtime.interrupted.isEmpty, runtime.historyWarning.isEmpty,
                  runtime.storesHistory || (runtime.messages.isEmpty && runtime.history.isEmpty) else {
                return text("Save your chats and clear any draft before restarting.",
                            "Сохраните чаты и уберите черновик перед перезапуском.")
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
        let view = StudioPanel(runtime: runtime, catalog: catalog, web: web) { [weak self] action in
            self?.performPanelAction(action)
        }
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.contentSize = host.view.fittingSize
        panel.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        host.view.window?.makeKey()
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
        case .browser: browser()
        case .disableWeb: disableWeb()
        case .library: library()
        case .api: localAPI()
        case .server: server()
        case .settings: settings()
        case .more: allCommands()
        case .quit: quit()
        case .start, .stop: break
        }
    }

    private func installCommands() {
        let main = NSMenu()
        let app = NSMenu()
        main.addItem(withTitle: "ZUN", action: nil, keyEquivalent: "").submenu = app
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
        if window.isVisible || window.isMiniaturized { presentWorkspace() }
        else { chat() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        UpdateTransfer.shared.installing ? .terminateCancel : .terminateNow
    }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        route.visible = window.occlusionState.contains(.visible)
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === updateWindow {
            UpdateTransfer.shared.postponeRestart()
            return
        }
        guard notification.object as? NSWindow === window else { return }
        route.visible = false
        if runtime.local != nil { runtime.stop() }
    }
    func applicationWillTerminate(_ notification: Notification) {
        web.stop()
        runtime.clearSessionKey()
        runtime.stop()
    }

    private func show(_ page: Page) {
        panel.close()
        catalog.libraryOpen = false
        route.search = ""
        route.page = page
        presentWorkspace()
    }

    private func presentWorkspace() {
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
        } else if runtime.helper == nil && catalog.gguf == nil && !catalog.mlx && !catalog.mirai {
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
        add(Page.network.title, #selector(localAPI), icon: Page.network.symbol)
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
    @objc private func settings() { show(.preferences) }
    @objc private func browser() { web.open() }
    @objc private func disableWeb() { web.stop() }
    @objc private func server() { show(.server) }
    @objc private func localAPI() { show(.network) }
    @objc private func chat() { show(.chat) }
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
    enum Action { case chat, browser, disableWeb, start, stop, library, server, api, settings, more, quit }

    @ObservedObject var runtime: Runtime
    @ObservedObject var catalog: Catalog
    @ObservedObject var web: WebChat
    @ObservedObject private var transfer = UpdateTransfer.shared
    let action: (Action) -> Void

    private var running: Bool { runtime.child != nil }
    private var model: String {
        if running, let active = runtime.status.model { return active }
        if catalog.localModel != nil { return catalog.localTitle }
        return catalog.gguf?.title ?? catalog.selection ?? text("Choose a model", "Выберите модель")
    }
    private var status: String {
        if !running {
            if catalog.progress != nil { return text("Installing model", "Установка модели") }
            if !catalog.downloadError.isEmpty { return text("Download failed", "Ошибка загрузки") }
            if catalog.hasPausedTransfer { return text("Download paused", "Загрузка на паузе") }
        }
        if catalog.completedDownload != nil && !running { return text("Download complete", "Загрузка завершена") }
        if runtime.status.state == "stopping" { return runtime.label }
        if runtime.cooling { return text("Cooling down", "Охлаждение") }
        if runtime.asking { return text("Generating", "Генерация") }
        if runtime.servingClients && runtime.ready { return text("Local API active", "Локальный API включён") }
        return running ? runtime.label : text("Idle", "В покое")
    }
    private var needsRuntime: Bool {
        catalog.serverMode && catalog.gguf == nil && !catalog.mlx && !catalog.mirai && runtime.helper == nil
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
        VStack(spacing: 13) {
            HStack(spacing: 10) {
                ZunFox(size: 34, mood: runtime.cooling ? .cooling : issue != nil ? .attention :
                        runtime.asking || catalog.progress != nil ? .working : runtime.ready ? .ready : .idle)
                    .foregroundStyle(.orange)
                    .opacity(running || catalog.completedDownload != nil ? 1 : 0.7)
                    .overlay(alignment: .topTrailing) {
                        if issue != nil || runtime.cooling {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        } else if transfer.release != nil {
                            Circle().fill(.orange).frame(width: 8, height: 8)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text("ZUN").font(.system(size: 16, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle().fill(runtime.asking || runtime.cooling ? Color.orange :
                                      runtime.ready ? .green : .secondary)
                            .frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                icon("gearshape", text("Settings", "Настройки"), .settings)
                icon("ellipsis.circle", text("All commands", "Все команды"), .more)
            }
            if catalog.progress != nil || catalog.hasPausedTransfer || !catalog.downloadError.isEmpty {
                transferRow
            }
            let setup = !running && catalog.selection == nil && catalog.ggufs.isEmpty && catalog.models.isEmpty
            if running || (!setup && catalog.progress == nil && !catalog.hasPausedTransfer) {
                modelRow
            }
            UpdateRow()
            command(setup ? text("Set up ZUN", "Настроить ZUN") : text("Open chat", "Открыть чат"),
                    setup ? "sparkles" : "bubble.left.fill", .chat)
                .buttonStyle(.borderedProminent).tint(.orange).controlSize(.large)
            HStack(spacing: 12) {
                Button { action(.library) } label: {
                    Label(text("Models", "Модели"), systemImage: "square.stack.3d.up")
                }
                Button { action(.api) } label: {
                    Label(Page.network.title, systemImage: Page.network.symbol)
                }
                Spacer(minLength: 0)
                icon("safari", text("Browser chat", "Чат в браузере"), .browser)
                if web.running {
                    icon("network.slash", text("Disable web access", "Отключить веб-доступ"), .disableWeb)
                }
                icon("power", text("Quit ZUN", "Выйти из ZUN"), .quit)
            }.buttonStyle(.borderless).font(.callout)
        }.padding(15).frame(width: 332).fixedSize(horizontal: false, vertical: true)
            .background(.ultraThinMaterial)
    }

    private var transferRow: some View {
        Button { action(.library) } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.orange)
                    Text(verbatim: catalog.downloadName).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption)
                }
                if let progress = catalog.progress {
                    if catalog.preparingRuntime || progress >= 1 {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(catalog.preparingRuntime ? text("Preparing runtime…", "Подготовка движка…") :
                                    text("Checking files…", "Проверка файлов…"))
                        }
                    } else {
                        HStack {
                            ProgressView(value: progress).tint(.orange)
                            Text(progress, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                        }
                        Text(verbatim: catalog.transferDetail).lineLimit(2).foregroundStyle(.secondary)
                    }
                } else {
                    Text(catalog.downloadError.isEmpty ? text("Paused · Open to resume", "На паузе · Открыть для продолжения") :
                         text("Download failed · View details", "Ошибка загрузки · Подробнее")).foregroundStyle(.orange)
                }
            }.font(.caption.monospacedDigit()).padding(12)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain)
    }

    private var modelRow: some View {
            VStack(alignment: .leading, spacing: 10) {
                Button { action(.library) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "cube").foregroundStyle(.orange)
                        Text(verbatim: model).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(model)
                    .accessibilityLabel(text("Models", "Модели")).accessibilityValue(model)
                if catalog.gguf != nil || catalog.mirai {
                    HStack {
                        Text(text("Performance", "Производительность")).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        PerformanceMenu(active: runtime.activeMode)
                    }.font(.callout)
                }
                if let issue {
                    Text(verbatim: issue).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).help(issue)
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
            }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func command(_ title: String, _ symbol: String, _ command: Action) -> some View {
        Button { action(command) } label: {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity)
        }
    }

    private func icon(_ symbol: String, _ title: String, _ command: Action) -> some View {
        Button { action(command) } label: { Image(systemName: symbol).frame(width: 20, height: 20) }
            .buttonStyle(.borderless).help(title).accessibilityLabel(title)
    }
}

struct MenuIdentity: View {
    @ObservedObject var runtime: Runtime
    @ObservedObject var catalog: Catalog

    var body: some View {
        HStack(spacing: 11) {
            Image(nsImage: fox).resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text("ZUN").font(.system(size: 14, weight: .semibold))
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

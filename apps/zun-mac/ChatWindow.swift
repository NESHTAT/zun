import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

@MainActor
func workspaceWindow(_ host: NSHostingController<ChatWindow>) -> NSWindow {
    // Let the user, not the current SwiftUI page's ideal size, size the window.
    host.sizingOptions = []
    let window = NSWindow(contentViewController: host)
    window.title = "ZUN"
    window.titleVisibility = .hidden
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.contentMinSize = NSSize(width: 820, height: 540)
    window.isReleasedWhenClosed = false
    return window
}

enum ChatPeriod: CaseIterable {
    case pinned, today, yesterday, week, earlier, undated

    var title: String {
        switch self {
        case .pinned: text("Pinned", "Закреплённые")
        case .today: text("Today", "Сегодня")
        case .yesterday: text("Yesterday", "Вчера")
        case .week: text("Previous 7 days", "За последнюю неделю")
        case .earlier: text("Earlier", "Ранее")
        case .undated: text("Undated", "Без даты")
        }
    }

    static func group(_ record: ChatRecord, now: Date, calendar: Calendar) -> Self {
        if record.isPinned { return .pinned }
        guard let date = record.lastReplyAt else { return .undated }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                          to: calendar.startOfDay(for: now)).day ?? -1
        switch days {
        case 0: return .today
        case 1: return .yesterday
        case 2...7: return .week
        case 8...: return .earlier
        default: return .undated
        }
    }
}

struct ChatWindow: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    @ObservedObject var route: Route
    let show: (Page) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @AppStorage("appearance") private var theme = "system"
    @AppStorage(DockVisibility.key) private var showInDock = true
    @AppStorage("browserChatHistory") private var browserHistory = false
    @ViewState private var sidebar = true
    @ViewState private var launcherOpen = false
    @ViewState private var launcherRAM: Int64?
    @ViewState private var inspectorChoice: Bool?
    @ViewState private var wide = false
    private var inspector: Bool {
        get { inspectorChoice ?? (wide && !choosing && !route.editorOpen) }
        nonmutating set { inspectorChoice = newValue }
    }
    private enum InspectorTab { case profile, activity, session }
    @ViewState private var inspectorTab = InspectorTab.session
    @ViewState private var search = ""
    @ViewState private var projectFilter: ChatProjectChoice?
    @ViewState private var filteringProjects = false
    @ViewState private var historyDay = Date.now
    @ViewState private var archive: ChatRecord?
    private enum RenameTarget { case active(UUID), saved(UUID) }
    @ViewState private var renaming: RenameTarget?
    @ViewState private var newTitle = ""
    @ViewState private var transferError = ""
    @ViewState private var entered = false
    @ViewState private var entranceStart: Date?
    private var introducing: Bool {
        !entered && !reducedMotion && showingChat && empty && !runtime.hasDraft &&
            !route.editorOpen && !runtime.asking && runtime.problem.isEmpty
    }

    private func finishEntrance() {
        entered = true
        entranceStart = nil
    }

    // The menu-bar app builds its hosting view before the window is shown.
    @MainActor private func presentEntrance() async {
        guard !entered, !Task.isCancelled else { return }
        guard route.visible && introducing else {
            if entranceStart != nil || route.visible { finishEntrance() }
            return
        }
        entranceStart = .now
        do { try await Task.sleep(for: .seconds(ChatEntrance.duration)) } catch { return }
        finishEntrance()
    }

    private var entrancePhase: Bool? { route.visible ? introducing : nil }

    private func openingFox(size: CGFloat) -> some View {
        ZunFox(size: size, mood: foxMood)
            .opacity(introducing ? 0 : 1)
            .anchorPreference(key: FoxDestination.self, value: .bounds) { $0 }
    }
    @ViewState private var followBottom = true
    @ViewState private var hoveredQuestion: UUID?
    @ViewState private var expandedReasoning: UUID?
    @ViewState private var smartOpen = false
    @ViewState private var preparingFirstModel = false
    private var directChat: Bool {
        preparingFirstModel && route.visible && showingChat && !choosing &&
            canChoose && catalog.selection != nil && catalog.completedDownload != nil
    }
    private var chatArrival: Animation? {
        directChat && !reducedMotion ? .easeOut(duration: 0.16).delay(0.09) : nil
    }
    private var setupTransition: AnyTransition {
        guard preparingFirstModel && !reducedMotion else { return lift }
        return .asymmetric(insertion: lift, removal: .opacity.animation(.easeOut(duration: 0.09)))
    }
    @AppStorage("modelWelcomeCompleted") private var modelWelcomeCompleted = false
    @FocusState private var welcomeFocused: Bool
    @ViewState private var showAlternatives = false
    @ViewState private var estimateOpen = false
    @ViewState private var snapshot: SmartSelect?
    @ViewState private var revealingMac = false
    @ViewState private var previewRAM: Int64?
    @AppStorage("studioGoal") private var goal: SmartSelect.Goal = .chat
    @AppStorage("studioMode") private var mode: SmartSelect.Mode = .auto
    @AppStorage("studioIdle") private var idle = 0
    @AppStorage("studioExpert") private var expert = false
    @ViewState private var attachment = ""
    @ViewState private var reviewFiles: [URL] = []
    @ViewState private var attachmentError = ""
    @ViewState private var reviewingText = false
    @ViewState private var dropTarget = false
    @StateObject private var voice = ChatDictation()
    @StateObject private var speech = AnswerSpeech()
    @ViewState private var confirmStorage = false
    @FocusState private var focused: Bool
    @FocusState private var searchingChats: Bool
    @ViewState private var finding = false
    @ViewState private var savingReply: Message?
    @ViewState private var foundMessage: UUID?
    private struct FindTarget: Hashable { let id: UUID }

    private func closeFind() {
        finding = false
        foundMessage = nil
    }

    private func neutral(_ dark: Double, _ light: Double) -> Color {
        Color(white: (scheme == .dark ? dark : light) / 255)
    }
    private var surface: Color { neutral(25, 255) }
    private var panel: Color { neutral(16, 244) }
    private var elevated: Color { neutral(38, 242) }
    private var accent: Color { neutral(248, 20) }
    private var messages: [Message] { archive?.messages ?? runtime.messages }
    private var external: Bool { runtime.child != nil && runtime.local == nil }
    #if ZUN_WORKSPACE_TEST
    private var metal: WorkspaceMenu.Snapshot? {
        get { route.engineFixture }
        nonmutating set { route.engineFixture = newValue }
    }
    #else
    @ViewState private var metal: WorkspaceMenu.Snapshot?
    #endif
    @AppStorage(WorkspaceEngine.key) private var workspacePreference = "auto"
    private var workspaceEngine: WorkspaceEngine {
        metal?.engine(for: workspacePreference) ?? WorkspaceEngine(rawValue: workspacePreference) ?? .metal
    }
    @ViewState private var changingMetal = false
    @ViewState private var engineSettingsOpen = false
    private var ended: Bool { !catalog.optimized && runtime.child == nil && !runtime.messages.isEmpty }
    private var model: String { runtime.chatModelTitle(catalog) }
    private var canSend: Bool {
        !voice.active && archive == nil && !runtime.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            runtime.canSubmit(catalog)
    }
    private var busy: Bool { archive == nil && runtime.asking && runtime.local?.checking != true }
    private var partial: Bool { archive == nil && !runtime.interrupted.isEmpty && !busy }
    private var empty: Bool { messages.isEmpty && !busy && !partial }
    private var canChoose: Bool {
        empty && archive == nil && runtime.child == nil && runtime.local == nil && !runtime.asking
    }
    private var noModels: Bool {
        catalog.ggufs.isEmpty && !catalog.models.contains { $0.missing.isEmpty }
    }
    private var choosing: Bool {
        canChoose && (smartOpen || (!catalog.optimized && catalog.root != nil && !catalog.busy && noModels))
    }
    private var needsWelcome: Bool {
        !modelWelcomeCompleted && !smartOpen && noModels && catalog.models.isEmpty &&
            catalog.progress == nil && !catalog.hasPausedTransfer && catalog.message == nil &&
            catalog.downloadError.isEmpty && catalog.pendingSource == nil &&
            runtime.history.isEmpty && !runtime.hasDraft && runtime.problem.isEmpty
    }
    private var motion: Animation? { reducedMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.22) }
    private var panelMotion: Animation? { reducedMotion ? nil : .easeOut(duration: 0.2) }
    private var lift: AnyTransition {
        reducedMotion ? .identity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 8)),
                                               removal: .opacity.combined(with: .offset(y: -5)))
    }

    private var showingChat: Bool { route.page == .chat && !catalog.libraryOpen && !route.projectsOpen }
    private var needsMemoryPreview: Bool {
        guard route.visible, showingChat, route.memoryWait == nil, !catalog.optimized, !external, !choosing else { return false }
        return (empty && (catalog.mirai || catalog.mlx || catalog.gguf != nil)) ||
            (inspector && inspectorTab == .profile && catalog.gguf != nil)
    }

    var body: some View {
        ZStack {
            conversation
                .opacity(showingChat ? 1 : 0)
                .disabled(!showingChat)
                .allowsHitTesting(showingChat)
                .accessibilityHidden(!showingChat)
            if catalog.libraryOpen {
                GeometryReader { area in
                    HStack(spacing: 0) {
                        if area.size.width >= 1000 {
                            navigation(expanded: sidebar, width: 224)
                        }
                        ModelLibrary(catalog: catalog, runtime: runtime, windowVisible: route.visible,
                                     waiting: route.memoryWait != nil)
                            .padding(.top, area.size.width >= 1000 ? 0 : 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.background(surface)
                }
            } else if route.page == .chat && route.projectsOpen {
                ProjectLibrary(file: route.projectFile, document: route.document, runtime: runtime,
                               selected: $route.selectedProject) { destination in
                    route.projectsOpen = false
                    switch destination {
                    case .back: break
                    case .editor: inspector = false; route.editorOpen = true
                    case .chat(let record):
                        route.editorOpen = false
                        smartOpen = false
                        archive = record
                    }
                }.background(surface)
            } else if route.page != .chat {
                SettingsWindow(catalog: catalog, runtime: runtime, route: route,
                               openChat: { show(.chat) }) { preferences }
            }
        }
        .frame(minWidth: 820, minHeight: 540)
        .overlayPreferenceValue(FoxDestination.self) { anchor in
            if introducing {
                GeometryReader { area in
                    ChatEntrance(start: entranceStart, destination: anchor.map { area[$0] })
                        .overlay {
                            Button(action: finishEntrance) {
                                Color.clear.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(text("Skip introduction", "Пропустить заставку"))
                        }
                }.transition(.identity)
            }
        }
        .ignoresSafeArea()
        .task(id: entrancePhase) { await presentEntrance() }
        .tint(accent)
        .previewMemory(while: needsMemoryPreview, into: $previewRAM)
        .animation(motion, value: showingChat)
        .onChange(of: catalog.libraryOpen) { if catalog.libraryOpen { route.projectsOpen = false; route.page = .chat } }
        .onChange(of: showingChat) {
            if !showingChat { closeFind(); launcherOpen = false; speech.stop(); voice.cancel(); searchingChats = false }
            focused = showingChat && archive == nil && !choosing && !runtime.asking
        }
        .onChange(of: theme) { applyTheme() }
        .onChange(of: runtime.messages.first?.id) { archive = nil }
        .onChange(of: catalog.optimized) {
            archive = nil
            smartOpen = false
            runtime.photo = nil
            if !catalog.restoredFromFermion { runtime.clearServerNote() }
        }
        .onChange(of: waitEligible) { if !waitEligible { route.memoryWait = nil } }
        .onChange(of: catalog.selectionID) { route.memoryWait = nil }
        .onChange(of: workspacePreference) { route.memoryWait = nil }
        .task(id: route.memoryWait?.id) { await awaitMemory() }
        .task(id: catalog.optimized && showingChat && route.visible && route.memoryWait == nil) {
            #if !ZUN_WORKSPACE_TEST
            guard catalog.optimized && showingChat && route.visible && route.memoryWait == nil else { return }
            while !Task.isCancelled {
                let snapshot = try? await WorkspaceChat.shared.snapshot()
                if Task.isCancelled { return }
                metal = snapshot
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
            #endif
        }
    }

    private var waitEligible: Bool {
        showingChat && canChoose && !choosing && !changingMetal && !catalog.busy &&
            catalog.progress == nil && (catalog.optimized || (catalog.mirai && runtime.canStart(catalog)))
    }

    private func memoryCard(_ available: Int64?, required: Int64 = Mirai.minimumAvailable, context: Int,
                            target: LaunchWait.Target) -> some View {
        MiraiMemoryCard(available: available, threshold: required, context: context,
                        waiting: route.memoryWait != nil, toggleWait: waitEligible ? {
            route.memoryWait = route.memoryWait == nil ? LaunchWait(selection: catalog.selectionID, target: target, required: required) : nil
        } : nil)
    }

    @MainActor private func awaitMemory() async {
        guard var wait = route.memoryWait else { return }
        defer { if route.memoryWait?.id == wait.id { route.memoryWait = nil } }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(4), tolerance: .milliseconds(300)) } catch { return }
            guard route.memoryWait?.id == wait.id, waitEligible, catalog.selectionID == wait.selection else { return }
            let available: Int64?
            if catalog.optimized {
                let snapshot = try? await WorkspaceChat.shared.snapshot()
                guard !Task.isCancelled, route.memoryWait?.id == wait.id, catalog.selectionID == wait.selection else { return }
                metal = snapshot
                guard let snapshot, snapshot.launchTarget == wait.target,
                      let memory = snapshot.launchMemory, memory.required == wait.required,
                      memory.available < memory.required || snapshot.canLoad else { return }
                available = memory.available
            } else {
                guard wait.target == .desktop(context: runtime.miraiWindow.rawValue) else { return }
                available = estimatedFreeRAM()
                previewRAM = available
            }
            switch wait.sample(available, selection: catalog.selectionID, eligible: waitEligible) {
            case .wait: continue
            case .cancel: return
            case .launch:
                if catalog.optimized {
                    do {
                        guard let plan = try await WorkspaceChat.shared.prepareWarmup(after: wait),
                              !Task.isCancelled, route.memoryWait?.id == wait.id, waitEligible,
                              catalog.optimized, catalog.selectionID == wait.selection else { return }
                        route.memoryWait = nil
                        runMetalCommand { try await WorkspaceChat.shared.warmup(plan) }
                    } catch {
                        if !Task.isCancelled && route.memoryWait?.id == wait.id {
                            runtime.problem = text("Could not start the model. Check its status.",
                                                   "Не удалось запустить модель. Проверьте её состояние.")
                        }
                    }
                } else {
                    route.memoryWait = nil
                    runtime.start(catalog, sendDraft: false)
                }
                return
            }
        }
    }

    private func navigation(expanded: Bool, width: CGFloat, compact: Bool = false) -> some View {
        history(expanded: expanded, compact: compact)
            .frame(width: expanded ? width : 52, alignment: .leading)
            .frame(maxHeight: .infinity).clipped()
            .background(panel)
            .padding(.vertical, 7).padding(.leading, 7)
    }

    private var preferredProject: UUID? {
        if let archive {
            return runtime.history.first { $0.id == archive.id }?.projectID ?? route.selectedProject
        }
        return runtime.activeProject ?? route.selectedProject
    }

    private func chatColumn(left: Bool, tall: Bool) -> some View {
        VStack(spacing: 0) {
            toolbar(left: left)
            if choosing {
                if needsWelcome {
                    modelWelcome.transition(lift)
                } else {
                    smartSelect.transition(setupTransition)
                }
            } else {
                if empty {
                    Spacer(minLength: 0)
                    if tall && !expert {
                        openingFox(size: 56).padding(.bottom, 14)
                    }
                    welcome.padding(.horizontal, 24).padding(.bottom, tall ? 26 : 18).transition(lift)
                } else {
                    if finding {
                        ChatFind(messages: messages, selected: $foundMessage, close: closeFind)
                    }
                    feed.transition(lift)
                }
                footer.frame(maxWidth: empty ? 660 : 728).padding(.horizontal, 22)
                    .padding(.top, empty ? 0 : 8)
                    .padding(.bottom, empty && tall ? 70 : 14)
                if empty { Spacer(minLength: 0) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(surface)
        .onChange(of: messages.last?.id) { closeFind() }
        .onChange(of: route.editorOpen) { closeFind() }
        .onDisappear { closeFind() }
        .sheet(item: $savingReply) { reply in
            SaveProjectReply(reply: reply, file: route.projectFile, preferred: preferredProject) {
                route.selectedProject = $0
            }
        }
    }

    private var conversationLayout: some View {
        GeometryReader { geo in
            let split = route.editorOpen && geo.size.width >= 1020
            let left = sidebar && (!inspector || geo.size.width >= 1050) && (!split || geo.size.width >= 1220)
            HStack(spacing: 0) {
                let panelWidth: CGFloat = geo.size.width < 1100 ? 206 : 231
                navigation(expanded: left, width: panelWidth, compact: geo.size.height < 630)
                if !route.editorOpen || split {
                    chatColumn(left: left, tall: geo.size.height > 620)
                }
                if route.editorOpen {
                    LocalEditor(document: route.document, runtime: runtime, projectFile: route.projectFile, inserted: {
                        archive = nil
                        smartOpen = false
                    }, selectionInserted: {
                        archive = nil
                        smartOpen = false
                        if !split { route.editorOpen = false }
                        focused = true
                    }) {
                        route.editorOpen = false
                        focused = !runtime.asking && archive == nil && !choosing
                    }
                    .frame(width: split ? min(660, geo.size.width * (left ? 0.39 : 0.46)) : nil)
                    .frame(maxHeight: .infinity)
                    .background(surface, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.vertical, 7).padding(.trailing, 7)
                } else if inspector {
                    details.frame(width: min(330, max(264, geo.size.width * 0.22))).background(panel)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .background(panel)
            .onChange(of: geo.size.width >= 1140, initial: true) { _, value in wide = value }
            .animation(chatArrival ?? panelMotion, value: inspector)
            .animation(chatArrival, value: choosing)
            .animation(panelMotion, value: left)
            .animation(reducedMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.32), value: empty)
            .animation(motion, value: archive?.id)
            .animation(motion, value: runtime.problem)
        }
        .frame(minWidth: 820, minHeight: 540)
        .ignoresSafeArea()
        .foregroundStyle(neutral(245, 26))
        .tint(accent)
    }

    private var conversationSheets: some View {
        conversationLayout
        .overlay(alignment: .top) {
            if let name = catalog.completedDownload, !directChat {
                HStack {
                    Label(text("Download complete", "Загрузка завершена"), systemImage: "checkmark.circle.fill")
                    Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                    Button(text("Dismiss", "Закрыть")) { catalog.completedDownload = nil }
                }.padding(12).frame(maxWidth: 470).background(.regularMaterial, in: Capsule())
                    .padding(.top, 56).task(id: name) {
                        try? await Task.sleep(for: .seconds(6))
                        if !Task.isCancelled, catalog.completedDownload == name { catalog.completedDownload = nil }
                    }
            }
        }
        .sheet(isPresented: Binding(get: { !reviewFiles.isEmpty }, set: { if !$0 { reviewFiles = [] } }),
               onDismiss: { focused = true }) {
            DocumentReview(source: .files(reviewFiles), runtime: runtime)
        }
        .sheet(isPresented: $reviewingText, onDismiss: { attachment = ""; focused = true }) {
            let available = runtime.remainingExcerptBytes
            let tooLarge = attachment.utf8.count > available
            VStack(alignment: .leading, spacing: 14) {
                Text(text("Review before inserting", "Проверьте текст перед вставкой")).font(.headline)
                Text(text("Remove private data and secrets. Nothing is sent until you submit.",
                          "Уберите личные данные и секреты. Текст попадёт в черновик, не в запрос."))
                TextEditor(text: $attachment).font(.body.monospaced())
                if tooLarge || available == 0 {
                    Text(DocumentExcerpts.limitHint(available)).font(.callout)
                }
                HStack {
                    Button(text("Cancel", "Отменить")) { reviewingText = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Text("\(attachment.utf8.count) / \(available) B").font(.caption.monospacedDigit())
                        .foregroundStyle(tooLarge ? Color.orange : .secondary)
                    Button(text("Insert in draft", "Вставить в черновик")) {
                        guard runtime.insertExcerpt(attachment) else { return }
                        reviewingText = false
                    }.disabled(runtime.asking || runtime.pendingQuestion != nil || runtime.dictating || tooLarge ||
                               attachment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(20).frame(width: 520, height: 380)
        }
    }

    private var conversation: some View {
        conversationSheets
        .onAppear {
            applyTheme()
            focused = true
        }
        .onChange(of: catalog.selectionID) {
            runtime.lookupMode = .off
            runtime.photo = nil
            if catalog.selection != nil { smartOpen = false }
        }
        .onChange(of: canChoose) { if !canChoose { smartOpen = false } }
        .onChange(of: route.projectsOpen) {
            if route.projectsOpen { projectFilter = nil; filteringProjects = false }
        }
        .onChange(of: route.visible && showingChat && choosing && noModels && catalog.progress != nil,
                  initial: true) { _, preparing in
            if directChat {
                catalog.completedDownload = nil
                if search.isEmpty && !route.editorOpen {
                    searchingChats = false
                    focused = true
                }
            }
            preparingFirstModel = preparing
        }
        .onChange(of: choosing) { if showingChat && !choosing && canChoose && !searchingChats { focused = true } }
        .onChange(of: catalog.selection) {
            if !catalog.restoredFromFermion { runtime.clearServerNote() }
            if let selected = catalog.selection, selected != InklingSource.folder, runtime.persona?.lora != nil {
                runtime.apply(nil)
            }
        }
        .onChange(of: catalog.serverMode) { if !catalog.restoredFromFermion { runtime.clearServerNote() } }
        .onChange(of: runtime.asking) {
            if runtime.asking { speech.stop(); voice.cancel() }
            if showingChat && !route.editorOpen && !runtime.asking && !searchingChats && archive == nil && !choosing { focused = true }
        }
        .onChange(of: archive?.id) { closeFind(); speech.stop(); voice.cancel() }
        .onChange(of: runtime.messages.last?.id) { speech.stop(); voice.cancel() }
        .onChange(of: catalog.selectionID) { voice.cancel() }
        .onChange(of: route.visible) { if !route.visible { voice.cancel() } }
        .alert(text("Rename chat", "Переименовать чат"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(text("Title", "Название"), text: $newTitle)
            Button(text("Save", "Сохранить")) {
                switch renaming {
                case .active(let id) where runtime.messages.first?.id == id:
                    runtime.updateActiveLabel(title: newTitle)
                case .saved(let id):
                    if let i = runtime.history.firstIndex(where: { $0.id == id }) { runtime.history[i].rename(newTitle) }
                default: break
                }
            }
            Button(text("Cancel", "Отменить"), role: .cancel) {}
        }
        .onChange(of: voice.active) { runtime.dictating = voice.active }
        .onDisappear { speech.stop(); voice.cancel(); runtime.dictating = false }
    }

    private func applyTheme() {
        NSApp.appearance = theme == "system" ? nil : NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
    }

    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MotionSymbol(name: symbol)
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle()).foregroundStyle(.secondary).help(title).accessibilityLabel(title)
    }

    private func fresh() {
        route.editorOpen = false
        catalog.libraryOpen = false
        voice.cancel()
        searchingChats = false
        archive = nil
        search = ""
        projectFilter = nil
        runtime.newChat()
        focused = true
    }

    private func openLauncher() {
        launcherRAM = estimatedFreeRAM()
        launcherOpen = true
    }

    private func findModels() {
        launcherOpen = false
        catalog.openSearch = true
        catalog.libraryOpen = true
    }

    private var modelControl: some View {
        Button(action: openLauncher) {
            HStack(spacing: 5) {
                Text(model).font(.chat(14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }.frame(maxWidth: 188, minHeight: 34, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .help(model + " · ⇧⌘M").keyboardShortcut("m", modifiers: [.command, .shift])
            .popover(isPresented: $launcherOpen, arrowEdge: .top) { launcher }
    }

    private func toolbar(left: Bool) -> some View {
        HStack(spacing: 8) {
            if !left { Color.clear.frame(width: 14, height: 1) }
            if !choosing { modelControl }
            toolbarStatus
        }.padding(.horizontal, 18).frame(height: 60)
    }

    private var launcher: some View {
        ModelLauncher(models: modelChoices, available: launcherRAM,
                      locked: runtime.child != nil || runtime.asking || runtime.pendingQuestion != nil ||
                        catalog.busy || catalog.progress != nil || changingMetal || (catalog.optimized && metal?.busy == true),
                      sessionActive: runtime.child != nil || (catalog.optimized && metal?.ready == true),
                      close: { launcherOpen = false },
                      find: findModels) {
            Button(Page.models.title) { launcherOpen = false; catalog.libraryOpen = true }.buttonStyle(.link)
            Menu {
                    if !catalog.optimized && !catalog.serverMode && !runtime.personas.isEmpty {
                        Section(text("Profiles", "Профили")) {
                            Button(text("Default", "По умолчанию")) { launcherOpen = false; runtime.apply(nil) }
                            ForEach(runtime.personas) { profile in
                                Button(profile.name) { launcherOpen = false; runtime.apply(profile) }
                                    .disabled(profile.lora != nil && !catalog.canAdapt)
                            }
                        }.disabled(runtime.child != nil || runtime.asking)
                    }
                    Divider()
                    if canChoose && !noModels {
                        Button(text("Help me choose", "Подобрать модель")) { launcherOpen = false; smartOpen = true }.disabled(catalog.busy)
                    }
                    Button(text("Models & profiles…", "Модели и профили…")) { launcherOpen = false; catalog.libraryOpen = true }
                    if !catalog.optimized {
                        Button(text("Model details…", "Сведения о моделях…")) { launcherOpen = false; show(.modelDetails) }
                        Button(text("External server…", "Внешний сервер…")) { launcherOpen = false; show(.server) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(text("More options", "Другие действия"))
        }
    }

    @ViewBuilder private var toolbarStatus: some View {
            Spacer(minLength: 0)
            if let progress = catalog.progress {
                Button { catalog.libraryOpen = true } label: {
                    HStack(spacing: 7) {
                        if catalog.preparingRuntime || progress >= 1 {
                            ProgressView().controlSize(.small)
                            Text(catalog.preparingRuntime ? text("Preparing", "Подготовка") : text("Checking", "Проверка"))
                        } else {
                            Image(systemName: "arrow.down.circle")
                            ProgressView(value: progress).frame(width: 64)
                            Text(progress, format: .percent.precision(.fractionLength(0)).rounded(rule: .down)).monospacedDigit()
                        }
                    }.font(.caption)
                }.buttonStyle(.plain).help([catalog.downloadName, catalog.transferDetail]
                    .filter { !$0.isEmpty }.joined(separator: "\n"))
            } else if catalog.hasPausedTransfer || !catalog.downloadError.isEmpty {
                Button { catalog.libraryOpen = true } label: {
                    if catalog.downloadError.isEmpty {
                        Label(text("Paused", "На паузе"), systemImage: "pause.circle")
                    } else {
                        Label(text("Download issue", "Ошибка загрузки"), systemImage: "exclamationmark.triangle")
                    }
                }.buttonStyle(.borderless).font(.caption).help(catalog.downloadName)
            }
            if catalog.optimized {
                if let metal {
                    ChatStatus(reply: runtime.liveReply, snapshot: metal, asking: runtime.asking,
                               searching: !runtime.lookupQuery.isEmpty, changing: changingMetal,
                               engine: workspaceEngine) { engineSettingsOpen = true }
                        .popover(isPresented: $engineSettingsOpen, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(text("Model settings", "Настройки модели"))
                                    .font(.chat(15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                                WorkspaceEngineMenu(state: metal, action: metalAction, expanded: true)
                                    .disabled(runtime.asking || changingMetal || route.memoryWait != nil)
                                if let notice = metal.shortNotice {
                                    Label(notice, systemImage: "exclamationmark.circle")
                                        .font(.chat(12)).fixedSize(horizontal: false, vertical: true)
                                }
                            }.padding(16).frame(width: 304)
                        }
                }
            }
            if !choosing && !messages.isEmpty && !route.editorOpen {
                icon("magnifyingglass", text("Find in chat", "Найти в чате") + " · ⌘F") {
                    if finding { closeFind() } else { finding = true }
                }.keyboardShortcut("f", modifiers: .command)
            }
            if !choosing && (!empty || runtime.pendingQuestion != nil || runtime.turnActivity.phase.ended) {
                icon("list.bullet.rectangle", text("Reply activity", "Активность ответа")) {
                    route.editorOpen = false
                    inspector = !inspector || inspectorTab != .activity
                    inspectorTab = .activity
                }.keyboardShortcut("i", modifiers: [.command, .shift])
            }
            icon("sidebar.right", text("Session panel", "Панель сеанса")) {
                route.editorOpen = false
                inspector.toggle()
            }
    }

    private func serverControl(expanded: Bool) -> some View {
        let managed = catalog.optimized
        let running = managed ? metal?.ready == true : runtime.child != nil
        let ready = managed ? metal?.ready == true : runtime.ready
        let action = running ? (managed ? text("Unload", "Выгрузить") : runtime.stopTitle) :
            text("Start model", "Запустить модель")
        let allowed = managed ? (running ? metal?.canUnload == true : metal?.canLoad != false) :
            (running ? runtime.status.state != "stopping" : runtime.canStart(catalog))
        return Button {
            if managed { metalAction(running ? "stop" : "warmup") }
            else if running { runtime.stop() }
            else { runtime.start(catalog) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: running ? "stop.fill" : "play.fill").font(.system(size: 10))
                    .frame(width: 27, height: 27).background(.primary.opacity(0.09), in: Circle())
                if expanded {
                    Text(ready ? text("Model ready", "Модель готова") : action)
                        .font(.chat(12, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                    Circle().fill(ready ? accent : running || changingMetal ? .secondary : .secondary.opacity(0.45))
                        .frame(width: 7, height: 7)
                }
            }.padding(.horizontal, 5).frame(height: 36).contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle(compact: true)).help(action).accessibilityLabel(action)
            .disabled(!allowed || !showingChat || changingMetal || runtime.asking || runtime.pendingQuestion != nil ||
                      (managed && metal?.busy == true))
    }

    private func shortcut(_ title: String, _ symbol: String, expanded: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                MotionSymbol(name: symbol).frame(width: 18).accessibilityHidden(true)
                if expanded {
                    Text(title).font(.chat(13)).fixedSize().transition(.opacity)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9).frame(height: 35).contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle(compact: true)).help(title).accessibilityLabel(title)
    }

    private func history(expanded: Bool, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 0 : 3) {
            HStack(spacing: 7) {
                Button {
                    if !expanded { inspector = false }
                    if !expanded && sidebar && route.editorOpen { route.editorOpen = false }
                    sidebar = !expanded
                } label: {
                    ZunFox(size: 30, mood: foxMood).frame(width: 36, height: 34)
                }.buttonStyle(ChatIconStyle(compact: true))
                    .accessibilityLabel(expanded ? text("Hide chats", "Скрыть чаты") : text("Show chats", "Показать чаты"))
                if expanded {
                    Text("ZUN").font(.chat(19, weight: .semibold)).tracking(-0.5).fixedSize()
                    Spacer()
                    icon("sidebar.left", text("Hide chats", "Скрыть чаты")) { sidebar = false }
                }
            }.padding(.top, compact ? 24 : 32).padding(.bottom, compact ? 3 : 10)
            shortcut(text("New chat", "Новый чат"), "square.and.pencil", expanded: expanded, action: fresh)
                .overlay(alignment: .trailing) {
                    if expanded { Text("⌘N").font(.caption).foregroundStyle(.secondary).padding(.trailing, 9).allowsHitTesting(false) }
                }
                .keyboardShortcut("n").help(text("New chat", "Новый чат") + " · ⌘N")
            HStack(spacing: 10) {
                Button {
                    if !expanded { inspector = false; sidebar = true }
                    DispatchQueue.main.async { searchingChats = true }
                } label: {
                    MotionSymbol(name: "magnifyingglass").frame(width: 18, height: 28)
                }.buttonStyle(.plain).keyboardShortcut("k")
                    .accessibilityLabel(text("Search chats", "Поиск чатов"))
                if expanded {
                TextField(text("Search", "Поиск"), text: $search).textFieldStyle(.plain)
                    .accessibilityLabel(text("Search chats", "Поиск чатов"))
                    .font(.chat(13, weight: .medium)).focused($searchingChats)
                    .onExitCommand {
                        if search.isEmpty {
                            searchingChats = false
                            focused = archive == nil && !choosing && !runtime.asking
                        } else { search = "" }
                    }
                if !search.isEmpty {
                    Button { search = ""; searchingChats = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(text("Clear search", "Очистить поиск"))
                } else if !searchingChats {
                    Text("⌘K").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                }
            }.padding(.horizontal, 9).frame(height: 35)
                .background(surface.opacity(searchingChats || !search.isEmpty ? 1 : 0), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(accent.opacity(searchingChats ? 0.45 : 0)).allowsHitTesting(false))
            VStack(spacing: 1) {
                HStack(spacing: 0) {
                    shortcut(text("Projects", "Проекты"), "folder", expanded: expanded) {
                        catalog.libraryOpen = false
                        if let project = projectFilter?.id {
                            route.selectedProject = project
                        } else if let id = archive?.id {
                            if let project = runtime.history.first(where: { $0.id == id })?.projectID {
                                route.selectedProject = project
                            }
                        } else if let project = runtime.activeProject {
                            route.selectedProject = project
                        }
                        route.projectsOpen = true
                    }.keyboardShortcut("p", modifiers: [.command, .shift])
                    if expanded {
                        icon(projectFilter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill",
                             text("Filter chats by project", "Фильтр чатов по проекту")) { filteringProjects = true }
                            .popover(isPresented: $filteringProjects, arrowEdge: .trailing) {
                                ChatProjectPicker(file: route.projectFile, selection: projectFilter?.id) { choice in
                                    filteringProjects = false
                                    withAnimation(motion) { projectFilter = choice }
                                }
                            }
                    }
                }
                shortcut(text("Models", "Модели"), "cube", expanded: expanded) {
                    catalog.openLocalModels = true
                    catalog.libraryOpen = true
                }
                    .background(.primary.opacity(catalog.libraryOpen ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 9))
                shortcut("Canvas", "doc.text", expanded: expanded) {
                    let open = catalog.libraryOpen || !route.editorOpen
                    catalog.libraryOpen = false
                    inspector = false
                    route.editorOpen = open
                }.keyboardShortcut("e", modifiers: [.command, .shift])
                    .background(.primary.opacity(route.editorOpen && showingChat ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 9))
                if choosing && canChoose && !noModels && !catalog.busy {
                    shortcut(text("Back to chat", "В чат"), "arrow.left", expanded: expanded, action: toggleSuggestion)
                        .disabled(catalog.progress != nil)
                }
                if catalog.progress != nil || catalog.hasPausedTransfer {
                    shortcut(text("Downloads", "Загрузки"), "arrow.down.circle", expanded: expanded, action: findModels)
                }
                moreTools(expanded: expanded)
            }
            if expanded {
            chatHistory.padding(.top, compact ? 3 : 9)
            if !runtime.messages.isEmpty && !runtime.storesHistory {
                Button { show(.preferences) } label: {
                    Label(text("Chats aren’t saved on quit", "Чаты не сохраняются при выходе"), systemImage: "clock.badge.questionmark")
                        .font(.chat(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(9)
                }.buttonStyle(ChatIconStyle(compact: true)).help(text("Chat settings", "Настройки чата"))
            }
            } else { Spacer(minLength: 0) }
            if catalog.optimized || catalog.hasPowerMode || catalog.mlx || runtime.child != nil {
                serverControl(expanded: expanded)
            }
            HStack {
                shortcut(text("Settings", "Настройки"), "gearshape", expanded: expanded) { show(.preferences) }
                if expanded {
                if expert { icon(Page.status.symbol, Page.status.title) { show(catalog.optimized ? .system : .status) } }
                Menu {
                    Picker(text("Theme", "Тема"), selection: $theme) {
                        Text(text("Light", "Светлая")).tag("light")
                        Text(text("Dark", "Тёмная")).tag("dark")
                        Text(text("System", "Системная")).tag("system")
                    }
                } label: {
                    // AppKit also exposes the menu image description to VoiceOver.
                    if let image = NSImage(systemSymbolName: "circle.lefthalf.filled",
                                           accessibilityDescription: text("Theme", "Тема")) {
                        Image(nsImage: image).frame(width: 28, height: 28)
                    } else {
                        Text(text("Theme", "Тема"))
                    }
                }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary).fixedSize()
                    .accessibilityLabel(text("Theme", "Тема")).help(text("Theme", "Тема"))
                }
            }.padding(.bottom, 14)
        }.padding(.horizontal, 8).clipped()
    }

    private func toggleSuggestion() {
        catalog.libraryOpen = false
        route.editorOpen = false
        smartOpen.toggle()
    }

    private func moreTools(expanded: Bool) -> some View {
        let title = text("More", "Ещё")
        return Menu {
            Button(action: findModels) { Label(text("Downloads", "Загрузки"), systemImage: "arrow.down.circle") }
            if !choosing && canChoose && !noModels && !catalog.busy {
                Button(action: toggleSuggestion) {
                    Label(text("Suggest for my Mac", "Подобрать для Mac"), systemImage: "wand.and.stars")
                }.disabled(catalog.progress != nil)
            }
            if catalog.optimized {
                Button { show(.workspace) } label: { Label(text("Manage", "Управление"), systemImage: "slider.horizontal.3") }
            } else if expert {
                Button {
                    catalog.openWorkshop = true
                    catalog.libraryOpen = true
                } label: { Label(text("Workshop", "Мастерская"), systemImage: "slider.horizontal.3") }
            }
            Divider()
            Button { show(.insights) } label: { Label(Page.insights.title, systemImage: Page.insights.symbol) }
            Button { show(.system) } label: { Label(Page.system.title, systemImage: Page.system.symbol) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "ellipsis").frame(width: 18)
                if expanded { Text(title).font(.chat(13)) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).frame(height: 35)
        }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(ChatIconStyle(compact: true))
            .help(title).accessibilityLabel(title)
    }

    private func historyHeading(_ title: String) -> some View {
        Text(title).font(.chat(12, weight: .medium)).foregroundStyle(neutral(168, 98))
            .padding(.leading, 10).padding(.top, 12).padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }

    private var chatHistory: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = projectFilter?.id
        let current = !runtime.messages.isEmpty && (project == nil || runtime.activeProject == project)
            && (query.isEmpty || runtime.activeTitle.localizedCaseInsensitiveContains(query)
            || runtime.messages.contains { $0.content.localizedCaseInsensitiveContains(query) })
        let results = runtime.history.filter { (project == nil || $0.projectID == project) && $0.matches(query) }.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            return ($0.lastReplyAt ?? .distantPast) > ($1.lastReplyAt ?? .distantPast)
        }
        return VStack(spacing: 0) {
            if let filter = projectFilter {
                Button {
                    withAnimation(motion) { projectFilter = nil }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "folder")
                        Text(verbatim: filter.title).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "xmark")
                    }.font(.chat(12, weight: .medium)).padding(.horizontal, 10).frame(height: 30)
                        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(ChatIconStyle(compact: true))
                    .accessibilityLabel(text("Clear project filter", "Сбросить фильтр проекта") + ": " + filter.title)
                    .help(filter.title + " · " + text("Show all chats", "Показать все чаты"))
                if query.isEmpty && !current && results.isEmpty {
                    historyHeading(text("No chats in this project", "В проекте пока нет чатов"))
                }
            }
            historyList(query: query, current: current, results: results).id(project)
        }
    }

    private func historyList(query: String, current: Bool, results: [ChatRecord]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if !query.isEmpty {
                    historyHeading(text("Results", "Результаты") + " · \(results.count + (current ? 1 : 0))")
                    if !current && results.isEmpty {
                        Text(text("Try a title or a word from a message.", "Введите название или слово из переписки."))
                            .font(.chat(13)).foregroundStyle(neutral(168, 98)).padding(.horizontal, 10)
                        Button(text("Clear search", "Сбросить поиск")) { search = ""; searchingChats = true }
                            .buttonStyle(.plain).padding(10)
                    }
                }
                if current, let first = runtime.messages.first {
                    row(runtime.activeTitle, selected: archive == nil && !catalog.libraryOpen, pinned: runtime.activePinned,
                        query: query, messages: runtime.messages) {
                        catalog.libraryOpen = false; route.editorOpen = false; archive = nil; focused = !runtime.asking
                    }.accessibilityHint(text("Current chat", "Текущий чат"))
                    .contextMenu {
                        Button(runtime.activePinned ? text("Unpin", "Открепить") : text("Pin", "Закрепить")) {
                            runtime.updateActiveLabel(pinned: !runtime.activePinned)
                        }
                        Button(text("Rename", "Переименовать")) { newTitle = runtime.activeTitle; renaming = .active(first.id) }
                    }
                }
                if query.isEmpty {
                    let calendar = Calendar.current
                    let groups = Dictionary(grouping: results) { ChatPeriod.group($0, now: historyDay, calendar: calendar) }
                    ForEach(ChatPeriod.allCases, id: \.self) { period in
                        if let records = groups[period] {
                            historyHeading(period.title)
                            ForEach(records) { savedRow($0) }
                        }
                    }
                } else {
                    ForEach(results) { savedRow($0, query: query) }
                }
            }
        }.id(query)
            .onAppear { historyDay = .now }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in historyDay = .now }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in historyDay = .now }
    }

    private func savedRow(_ item: ChatRecord, query: String = "") -> some View {
        row(item.title, selected: archive?.id == item.id && !catalog.libraryOpen, pinned: item.isPinned,
            query: query, messages: item.messages) {
            catalog.libraryOpen = false; route.editorOpen = false; archive = item
        }.contextMenu {
            Button(item.isPinned ? text("Unpin", "Открепить") : text("Pin", "Закрепить")) {
                if let i = runtime.history.firstIndex(where: { $0.id == item.id }) { runtime.history[i].togglePin() }
            }
            Button(text("Rename", "Переименовать")) { newTitle = item.title; renaming = .saved(item.id) }
            Button(text("Delete", "Удалить"), role: .destructive) {
                if archive?.id == item.id { archive = nil }
                runtime.history.removeAll { $0.id == item.id }
            }
        }
    }

    private func row(_ title: String, selected: Bool, pinned: Bool, query: String,
                     messages: [Message], action: @escaping () -> Void) -> some View {
        let hit = SidebarHit(title: title, messages: messages, query: query)
        let preview = hit?.inTitle == false
        let label = (pinned ? text("Pinned: ", "Закреплено: ") : "") + title
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: pinned ? "pin.fill" : selected ? "bubble.left.fill" : "bubble.left")
                    .font(.system(size: 12)).foregroundStyle(neutral(168, 98)).frame(width: 14)
                VStack(alignment: .leading, spacing: 3) {
                    if let hit, hit.inTitle {
                        hit.highlighted.font(.chat(13))
                    } else {
                        Text(verbatim: title).font(.chat(13))
                        if let hit {
                            hit.highlighted.font(.chat(12)).foregroundStyle(neutral(186, 90))
                        }
                    }
                }.lineLimit(1)
                Spacer(minLength: 0)
            }.padding(.horizontal, 10).frame(height: preview ? 49 : 33)
                .background(.primary.opacity(selected ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle(compact: true)).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(preview ? label + ". " + (hit?.summary ?? "") : label).help(title)
    }

    private func showRecommendation() {
        revealingMac = !reducedMotion
        withAnimation(motion) { modelWelcomeCompleted = true }
    }

    private var modelWelcome: some View {
        VStack(spacing: 0) {
            openingFox(size: 72).padding(.bottom, 20)
            Text(text("Welcome to ZUN", "Добро пожаловать в ZUN"))
                .font(.chat(28, weight: .medium)).tracking(-0.7)
                .accessibilityAddTraits(.isHeader)
            Text(text("Chat, write and work with code offline. ZUN runs the model on your Mac.",
                      "Общайтесь, пишите тексты и работайте с кодом без интернета. Модель работает на вашем Mac."))
                .font(.chat(15)).lineSpacing(3).foregroundStyle(neutral(186, 90))
                .frame(maxWidth: 400).padding(.top, 12).padding(.bottom, 28)
            Button(action: showRecommendation) {
                Text(text("Find a model for my Mac", "Подобрать модель"))
                    .font(.chat(14, weight: .semibold)).padding(.horizontal, 24)
                    .frame(height: 40).foregroundStyle(surface).background(accent, in: Capsule())
            }.buttonStyle(.plain)
                .focusable().focused($welcomeFocused)
                .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                    guard welcomeFocused && !introducing && showingChat else { return .ignored }
                    showRecommendation()
                    return .handled
                }
                .onChange(of: route.visible && showingChat && !introducing, initial: true) { _, visible in
                    if visible { welcomeFocused = true }
                }
            Button {
                catalog.libraryOpen = true
                modelWelcomeCompleted = true
            } label: {
                Text(text("Open library", "Открыть библиотеку"))
                    .font(.chat(14)).padding(.horizontal, 14).frame(height: 36)
            }.buttonStyle(ChatIconStyle()).padding(.top, 6)
        }
        .multilineTextAlignment(.center).padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func macDetail(_ title: String, _ symbol: String, _ value: String, step: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.chat(12)).foregroundStyle(neutral(186, 90))
            Text(verbatim: value).font(.chat(15, weight: .medium)).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .modifier(MacReveal(pending: revealingMac, step: step))
    }

    private func macOverview(_ info: SmartSelect) -> some View {
        HStack(alignment: .top, spacing: 16) {
            macDetail(text("Chip", "Чип"), "cpu", info.chip, step: 0)
            Spacer(minLength: 0)
            macDetail(text("Memory", "Память"), "memorychip", memory(info.ram), step: 1)
            Spacer(minLength: 0)
            macDetail(text("Free disk space", "Свободно на диске"), "internaldrive",
                      info.disk.map(memory) ?? "—", step: 2)
        }
        .padding(.vertical, 6)
        .onAppear { revealingMac = false }
    }

    private var smartSelect: some View {
        GeometryReader { area in
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if noModels && (catalog.progress != nil || catalog.hasPausedTransfer) {
                    VStack(spacing: 16) {
                        openingFox(size: 60)
                        Text(preparationTitle)
                            .font(.chat(24, weight: .medium)).tracking(-0.5)
                            .accessibilityAddTraits(.isHeader)
                            .contentTransition(reducedMotion ? .identity : .opacity)
                            .animation(motion, value: preparationTitle)
                        smartTransfer
                            .frame(minHeight: 112)
                        Button {
                            catalog.libraryOpen = true
                        } label: {
                            Text(text("Open library", "Открыть библиотеку"))
                                .font(.chat(14)).padding(.horizontal, 14).frame(height: 36)
                        }.buttonStyle(ChatIconStyle())
                    }.frame(maxWidth: .infinity)
                } else {
                HStack {
                    openingFox(size: 34)
                    Text(noModels ? text("A model for your Mac", "Модель для вашего Mac") : text("Choose a model", "Подберём модель"))
                        .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if snapshot?.options.contains(where: \.fits) == true {
                        icon("arrow.clockwise", text("Refresh estimate", "Обновить оценку")) { refreshSmartSelect() }
                    }
                    if !noModels { Button(text("Back to chat", "В чат")) { smartOpen = false }.keyboardShortcut(.cancelAction) }
                }
                if noModels {
                    if let info = snapshot {
                        macOverview(info)
                    }
                    Text(text("Choose a task to find a model that fits this Mac.",
                              "Выберите задачу, и ZUN подберёт модель для этого Mac."))
                        .font(.chat(13)).foregroundStyle(neutral(186, 90)).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 16) {
                    Picker(text("Task", "Задача"), selection: $goal) {
                        ForEach(SmartSelect.Goal.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.disabled(catalog.progress != nil)
                    modePicker
                }
                if let info = snapshot {
                    if !noModels {
                        Text(text("ZUN starts the downloaded model on this Mac with your first message.",
                                  "ZUN запустит скачанную модель на этом Mac с первого сообщения."))
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    smartTransfer
                    VStack(spacing: 9) { smartChoices(info) }
                        .modifier(MacReveal(pending: revealingMac && noModels, step: 3))
                    smartResources(info)
                } else { ProgressView(text("Checking this Mac…", "Проверка Mac…")) }
                }
            }.frame(maxWidth: noModels && !showAlternatives ? 490 : 640, alignment: .leading).padding(.horizontal, 24)
                .padding(.bottom, 24).frame(maxWidth: .infinity, minHeight: area.size.height)
        }
        }.task(id: catalog.root) { refreshSmartSelect() }
            .onChange(of: goal) { refreshSmartSelect() }
            .onChange(of: mode) { refreshSmartSelect() }
    }

    @ViewBuilder private func smartResources(_ info: SmartSelect) -> some View {
        let gpu = info.gpuCores.map { " · GPU × \($0)" } ?? ""
        let available = info.available.map(memory) ?? "—"
        let disk = info.disk.map(memory) ?? "—"
        HStack {
            Button { withAnimation(motion) { estimateOpen.toggle() } } label: {
                Label(text("How we choose", "Как устроен подбор"), systemImage: estimateOpen ? "chevron.down" : "chevron.right")
            }.buttonStyle(.plain).accessibilityValue(estimateOpen ? text("Expanded", "Раскрыто") : text("Collapsed", "Свёрнуто"))
            Spacer()
            Button {
                smartOpen = false
                catalog.openSearch = noModels
                catalog.libraryOpen = true
            } label: {
                Label(noModels ? text("Find a verified model", "Найти проверенную модель") :
                    text("Choose manually", "Выбрать вручную"), systemImage: noModels ? "magnifyingglass" : "books.vertical")
            }
        }
        if estimateOpen {
            if !noModels {
                Text("\(info.chip)\(gpu) · RAM \(memory(info.ram))").font(.headline)
            } else if let cores = info.gpuCores {
                Text("GPU × \(cores)").font(.headline)
            }
            Text(verbatim: "\(text("Available", "Свободно")) · RAM \(available)" +
                 (noModels ? "" : " · \(text("Disk", "Диск")) \(disk)"))
                .foregroundStyle(.secondary)
            Text(text("All six Qwen3 options are multilingual. Code and reasoning favor larger models. Documents leave more room for other apps. This is an estimate, not a speed test. Chat context: 4096 tokens. No tools are run.",
                      "Все шесть Qwen3 многоязычные. Для кода и рассуждений приоритет у крупных моделей, для документов оставляем больше памяти другим программам. Это оценка, не замер скорости. Контекст — 4096 токенов. Инструменты не запускаются."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func smartChoices(_ info: SmartSelect) -> some View {
        let best = info.options.first(where: \.fits)?.id
        if (!noModels || best == nil || showAlternatives || expert), let available = info.options.first?.available {
            HStack {
                Label(text("Available RAM", "Свободно RAM") + " · " + memory(available), systemImage: "memorychip")
                Spacer()
                Text(text("Estimate · 4K context", "Оценка · контекст 4K"))
            }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        if best == nil {
            HStack {
                Label(text("No model fits right now.", "Пока нет подходящей модели."), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Spacer()
                Button(text("Refresh estimate", "Обновить оценку")) { refreshSmartSelect() }
            }.padding(.bottom, 6)
        }
        let concise = noModels && best != nil
        ForEach(info.options.filter { !concise || showAlternatives || $0.id == best }) { option in
            smartCard(option, recommended: option.id == best)
        }
        if concise && info.options.count > 1 {
            Button(showAlternatives ? text("Only recommended", "Только рекомендованная") :
                    text("Compare all models", "Сравнить все модели")) { showAlternatives.toggle() }
                .buttonStyle(.link)
        }
    }

    private var modePicker: some View {
        Picker(text("Mode", "Режим"), selection: $mode) {
            ForEach(SmartSelect.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
        }.disabled(catalog.progress != nil)
    }

    private func refreshSmartSelect() {
        #if ZUN_WORKSPACE_TEST
        if let fixture = catalog.workspaceEstimate { snapshot = fixture; return }
        #endif
        snapshot = SmartSelect.snapshot(root: catalog.root, installed: catalog.ggufs, goal: goal, mode: mode)
    }

    private func smartCard(_ option: SmartSelect.Option, recommended: Bool) -> some View {
        let variant = option.variant
        let local = option.local.fileID != nil
        let action = local ? text("Verify & select", "Проверить и выбрать") : text("Download", "Скачать")
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(expert ? option.title : option.title.split(separator: "-").prefix(2).joined(separator: " "))
                            .font(.headline).help(option.title)
                        if recommended {
                            Label(text("Recommended", "Рекомендуем"), systemImage: "star.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(scheme == .dark ? Color.orange : Color(red: 0.60, green: 0.25, blue: 0))
                        }
                    }
                    let size = local ? text("On this Mac", "На Mac") : text("File ", "Файл ") + memory(variant.asset.size)
                    Text(verbatim: "\(option.purpose) · \(size)").font(.callout).foregroundStyle(neutral(186, 90))
                    if expert {
                        Text("GGUF · \(variant.revision.prefix(8))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button(action) {
                    guard canChoose else { return }
                    let current = SmartSelect.snapshot(root: catalog.root, installed: catalog.ggufs, keeping: option.id, goal: goal, mode: mode)
                    snapshot = current
                    guard current.options.contains(where: { $0.id == option.id && $0.fits && $0.local == option.local }) else { return }
                    catalog.installRecommended(variant)
                }.accessibilityLabel("\(action) · \(option.title)")
                    .buttonStyle(.bordered).tint(recommended ? .orange : nil)
                    .disabled(!option.fits || catalog.busy || catalog.preparingRuntime ||
                              catalog.progress != nil || catalog.hasPausedTransfer || catalog.root == nil)
            }
            ModelBudget(option: option).foregroundStyle(neutral(186, 90))
        }.padding(.horizontal, 14).padding(.vertical, 11)
            .background(recommended ? Color.orange.opacity(0.09) : Color.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.orange.opacity(recommended ? 0.32 : 0)) }
    }

    private var preparationTitle: String {
        guard let progress = catalog.progress else { return text("Download paused", "Загрузка приостановлена") }
        if catalog.preparingRuntime { return text("Preparing chat", "Готовим чат") }
        if progress >= 1 { return text("Checking files", "Проверяем файлы") }
        return text("Downloading model", "Скачиваем модель")
    }

    @ViewBuilder private var smartTransfer: some View {
        ModelTransfer(catalog: catalog, locked: runtime.child != nil || runtime.asking, showsStage: !noModels)
        if !catalog.downloadError.isEmpty {
            if let root = catalog.root {
                Button(text("Check models folder", "Проверить папку моделей")) {
                    NSWorkspace.shared.open(root)
                }
            }
        }
        if let message = catalog.message { Text(message).foregroundStyle(.orange) }
    }

    private var foxMood: ZunFox.Mood {
        if runtime.cooling { return .cooling }
        if !runtime.problem.isEmpty { return .attention }
        if runtime.asking || catalog.progress != nil { return .working }
        return (catalog.optimized ? metal?.ready == true : runtime.ready) ? .ready : .idle
    }

    private var welcome: some View {
        VStack(spacing: 13) {
            Text(text("How can I help?", "Чем могу помочь?"))
                .font(.chat(28, weight: .medium)).tracking(-0.7).accessibilityAddTraits(.isHeader)
            if catalog.optimized {
                if let snapshot = metal, let ram = snapshot.launchMemory {
                    memoryCard(ram.available, required: ram.required, context: snapshot.context(for: workspaceEngine),
                               target: snapshot.launchTarget)
                } else if let reason = metal?.guard {
                    Text(reason).foregroundStyle(.orange).font(.callout)
                }
            } else if !external && catalog.mirai {
                memoryCard(launchMemory, context: runtime.miraiWindow.rawValue,
                           target: .desktop(context: runtime.miraiWindow.rawValue))
            } else if !external && catalog.mlx {
                if let info = catalog.inspection, let parts = info.weights.shards {
                    if expert {
                        Text("Safetensors · \(parts) × · \(memory(info.weights.fileBytes))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let plan = try? MLXChat.plan(inspection: info, name: catalog.serverTitle, free: previewRAM),
                       expert || plan.status == "BLOCKED" || !plan.problems.isEmpty {
                        Text(plan.problems.first ?? plan.summary)
                            .font(.callout)
                            .foregroundStyle(plan.status == "BLOCKED" ? Color.orange : Color.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
            } else if !external, let file = catalog.gguf {
                VStack(spacing: 5) {
                    if expert {
                        Text("GGUF · \(memory(file.size))").font(.callout).foregroundStyle(.secondary)
                    }
                    if let available = previewRAM {
                        let allocation = runtime.allocation(for: file, available: available)
                        let plan = file.estimate(available: available, context: allocation.tokens, cache: allocation.cache)
                        if expert || plan.status == "BLOCKED" {
                            Text(plan.summary).font(.callout)
                                .foregroundStyle(plan.status == "BLOCKED" ? Color.orange : Color.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                }.padding(.horizontal, 24)
            } else if !catalog.busy && !catalog.serverMode && catalog.localModel == nil && runtime.child == nil {
                Button { catalog.libraryOpen = true } label: {
                    Label(text("Choose a model to start", "Выбрать модель для чата"), systemImage: "cube")
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        }.frame(maxWidth: .infinity)
    }

    private var showSuggestions: Bool { runtime.draft.isEmpty && !voice.active && runtime.photo == nil }

    private func suggestion(_ symbol: String, _ title: String, _ draft: String) -> some View {
        Button {
            guard showSuggestions, runtime.canSubmit(catalog) else { return }
            runtime.draft = draft
            focused = true
        } label: {
            Label(title, systemImage: symbol)
        }.disabled(!showSuggestions || !runtime.canSubmit(catalog))
    }

    private var feed: some View {
        ScrollViewReader { reader in
            GeometryReader { viewport in
            ScrollView {
                let latest = busy || partial ? messages.count : (messages.lastIndex { $0.role == "user" } ?? 0)
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(messages.prefix(latest)) { message in
                        searchableMessage(message)
                    }
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(messages.dropFirst(latest)) { message in
                            searchableMessage(message)
                        }
                        if busy { bubble(runtime.draft).padding(.bottom, 10) }
                        if partial && !runtime.interruptedPrompt.isEmpty { bubble(runtime.interruptedPrompt) }
                        if busy { reply(nil) }
                        if partial {
                            reply(runtime.interrupted)
                            Text(text("Incomplete reply · Not saved", "Неполный ответ · Не сохранён"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: max(0, viewport.size.height - 46), alignment: .topLeading)
                    .id("latest")
                    Color.clear.frame(height: 1).id("end")
                }.padding(.vertical, 8).frame(maxWidth: 728).padding(.horizontal, 22)
                    .frame(maxWidth: .infinity)
                    .background {
                        GeometryReader { content in
                            Color.clear
                                .onChange(of: content.frame(in: .named("chatFeed"))) {
                                    followBottom = content.frame(in: .named("chatFeed")).maxY < viewport.size.height + 52
                                }
                        }
                    }
            }
            .coordinateSpace(name: "chatFeed")
            .onAppear { reader.scrollTo("latest", anchor: .top) }
            .onChange(of: foundMessage) {
                if let foundMessage { reader.scrollTo(FindTarget(id: foundMessage), anchor: .top) }
            }
            .onChange(of: archive?.id) { reader.scrollTo("latest", anchor: .top) }
            .onChange(of: busy) {
                if busy { withAnimation(motion) { reader.scrollTo("latest", anchor: .top) } }
            }
            .onChange(of: busy || partial ? nil : messages.last?.id) { old, new in
                // Switching branches can replace a turn without changing its length.
                // Don't pull the reader back up when a stream finishes.
                if old != nil && new != nil {
                    withAnimation(motion) { reader.scrollTo("latest", anchor: .top) }
                }
            }
            .overlay(alignment: .bottom) {
                let title = text("Latest message", "К последнему сообщению")
                Button {
                    withAnimation(motion) { reader.scrollTo("end", anchor: .bottom) }
                } label: {
                    Image(systemName: "arrow.down").font(.system(size: 15, weight: .medium))
                        .frame(width: 34, height: 34)
                }.buttonStyle(ComposerAction(fill: accent, floating: true))
                    .help(title).accessibilityLabel(title)
                    .disabled(followBottom).allowsHitTesting(!followBottom).accessibilityHidden(followBottom)
                    .opacity(followBottom ? 0 : 1)
                    .animation(reducedMotion ? nil : .easeOut(duration: followBottom ? 0.10 : 0.18), value: followBottom)
                    .padding(.bottom, 14)
            }
            }
        }
    }

    private func searchableMessage(_ message: Message) -> some View {
        turnMessage(message)
            .background {
                if foundMessage == message.id {
                    RoundedRectangle(cornerRadius: 12).fill(accent.opacity(0.1))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.55)))
                        .padding(.horizontal, -7)
                }
            }
            .id(FindTarget(id: message.id))
    }

    @ViewBuilder private func turnMessage(_ message: Message) -> some View {
        if message.role == "user" {
            bubble(message.content)
                .overlay(alignment: .bottomTrailing) {
                    if archive == nil, runtime.ready || catalog.optimized, runtime.canBranch {
                        HStack(spacing: 2) {
                            icon("pencil", text("Edit as a branch", "Изменить в новой ветке")) {
                                runtime.revise(message, again: false, catalog: catalog)
                                focused = true
                            }
                            CopyButton(value: message.content, title: text("Copy question", "Скопировать вопрос"))
                        }.offset(y: 30).opacity(hoveredQuestion == message.id ? 1 : 0)
                    }
                }
                .padding(.bottom, 10)
                .contentShape(Rectangle().inset(by: -20))
                .onHover { inside in
                    if inside { hoveredQuestion = message.id }
                    else if hoveredQuestion == message.id { hoveredQuestion = nil }
                }
        } else {
            reply(message.content, reasoning: message.reasoning, message: message)
        }
    }

    private func bubble(_ value: String) -> some View {
        HStack {
            Spacer(minLength: 54)
            Text(verbatim: value).textSelection(.enabled).font(.chat(16)).lineSpacing(4)
                .padding(.horizontal, 18).padding(.vertical, 11)
                .background(neutral(44, 239), in: RoundedRectangle(cornerRadius: 21))
        }
    }

    private func reply(_ value: String?, reasoning: String = "", message: Message? = nil) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                if let message, !reasoning.isEmpty {
                    ReasoningView(content: reasoning, active: false,
                                  expanded: Binding(get: { expandedReasoning == message.id },
                                                    set: { expandedReasoning = $0 ? message.id : nil }))
                }
                if let value {
                    ChatMarkup(source: value).font(.chat(16)).lineSpacing(6)
                    if let message {
                        if let sources = message.info?.sources, !sources.isEmpty {
                            SourceCards(sources: sources).id(message.id)
                        }
                        AnswerBar(message: message, live: archive == nil,
                                  inOverview: inspector && inspectorTab == .session && !route.editorOpen && messages.last?.id == message.id,
                                  runtime: runtime,
                                  catalog: catalog, speech: speech, saveProject: { savingReply = message }, editDocument: {
                            inspector = false
                            route.document.append(message.content)
                            route.editorOpen = true
                        }) {
                            focused = !runtime.asking
                        }
                    } else { CopyButton(value: value, title: text("Copy reply", "Скопировать ответ")) }
                } else if !runtime.lookupQuery.isEmpty {
                    HStack(spacing: 9) {
                        Image(systemName: "globe")
                        Text(text("Searching the web", "Ищу в интернете")).font(.chat(13, weight: .medium))
                        Text(verbatim: runtime.lookupQuery).foregroundStyle(.secondary).lineLimit(1)
                    }.font(.chat(13)).padding(.horizontal, 13).frame(height: 34)
                        .background(.primary.opacity(0.07), in: Capsule()).help(runtime.lookupQuery)
                } else { LiveReplyView(reply: runtime.liveReply, expansion: $expandedReasoning) }
            }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var footer: some View {
        if let saved = archive {
            HStack {
                Button(text("Back to current chat", "Вернуться в текущий чат")) {
                    archive = nil
                    focused = !runtime.asking && !choosing
                }.keyboardShortcut(.cancelAction)
                if catalog.optimized || runtime.ready {
                    Button(text("Continue this chat", "Продолжить этот чат")) {
                        runtime.resumeChat(saved)
                        archive = nil
                        focused = true
                    }.buttonStyle(.borderedProminent).disabled(!runtime.canBranch || !runtime.interrupted.isEmpty)
                }
            }.controlSize(.large)
        } else {
            VStack(spacing: 10) {
                if !runtime.historyWarning.isEmpty { Text(runtime.historyWarning).foregroundStyle(.orange) }
                if !attachmentError.isEmpty {
                    HStack {
                        Label(attachmentError, systemImage: "exclamationmark.circle").font(.callout)
                        icon("xmark", text("Dismiss", "Закрыть")) { attachmentError = ""; focused = true }
                    }
                }
                if !voice.error.isEmpty {
                    HStack {
                        Text(voice.error).font(.callout).foregroundStyle(.secondary)
                        if let url = voice.permissionSettings {
                            Button("Открыть настройки") {
                                if NSWorkspace.shared.open(url) { voice.cancel() }
                            }.buttonStyle(.borderless)
                        }
                        icon("xmark", "Закрыть") { voice.cancel() }
                    }
                }
                if !runtime.problem.isEmpty {
                    HStack {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(runtime.problem).foregroundStyle(.secondary)
                        Spacer()
                        icon("xmark", text("Dismiss", "Закрыть")) { runtime.problem = "" }
                    }.font(.callout).padding(.horizontal, 8).transition(lift)
                }
                if !catalog.optimized && (catalog.serverMode || external) {
                    if catalog.hasPowerMode ? (external || catalog.message != nil || !runtime.serverNote.isEmpty) :
                       (expert || external || runtime.coolHelper(catalog) != nil || runtime.pendingQuestion != nil || runtime.stableSwap ||
                       !runtime.serverNote.isEmpty || catalog.message != nil || !runtime.canStart(catalog)) {
                        serverControls
                    }
                }
                composer
                if !catalog.optimized {
                    chatHint
                }
            }
        }
    }

    private var chatHint: some View {
        HStack {
            if runtime.cooling {
                Text(text("Waiting for <55 °C", "Ждём охлаждения до <55 °C"))
            } else if external || catalog.serverMode {
                if expert {
                    Text(text("Local · \(runtime.limit) tokens per reply", "Локально · до \(runtime.limit) токенов на ответ"))
                }
            } else if ended {
                Text(text("Next message starts a new chat", "Следующее сообщение — в новом чате"))
            } else if runtime.status.state == "waiting", let chat = runtime.local {
                Text(text("Next question: \(chat.submitted + 1)/\(LocalChat.turns) · 60 s",
                          "Следующий вопрос: \(chat.submitted + 1)/\(LocalChat.turns) · 60 с"))
            } else if (!empty || expert) && runtime.localThinking {
                Text(text("Thinking · One question · 64 tokens", "Размышления · Один вопрос · 64 токена"))
            } else if !empty || expert {
                Text(text("Up to \(LocalChat.turns) questions · \(runtime.localLimit) tokens per reply",
                          "До \(LocalChat.turns) вопросов · \(runtime.localLimit) токенов на ответ"))
            }
            Spacer()
            if !runtime.localNote.isEmpty || !runtime.turnMetrics.isEmpty {
                Button(text("Details", "Подробности")) { inspectorTab = .session; inspector = true }
            }
        }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
    }

    private var launchMemory: Int64? {
        #if ZUN_WORKSPACE_TEST
        if let preview = catalog.previewFree { return preview }
        #endif
        return previewRAM
    }

    private var serverControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if external && !runtime.ready { ProgressView().controlSize(.small) }
                else { Circle().fill(runtime.ready ? Color.green : .secondary).frame(width: 7, height: 7) }
                Text(catalog.mirai ? "Metal · \(runtime.miraiWindow.title)" : catalog.gguf?.daily == true ? "Qwen3.5 · 8K · Vision" : runtime.metalTarget(catalog)?.supervised == true ? "ZUN · \(runtime.qwenMode.title)" :
                     catalog.mlx ? "MLX · β" : catalog.gguf == nil ? "ZUN 0.1 · \(runtime.metalTarget(catalog)?.profile.capitalized ?? runtime.profile.capitalized)" : "GGUF")
                    .fontWeight(.medium).lineLimit(1)
                Spacer()
                if runtime.pendingQuestion != nil {
                    Text(runtime.label).foregroundStyle(.secondary)
                    Button(text("Cancel launch", "Отменить запуск")) { runtime.stop() }
                } else if external {
                    Text(runtime.label).foregroundStyle(.secondary)
                } else if catalog.mlx && MLXChat.executable == nil {
                    Text(text("Compatible MLX runtime missing.", "Нет совместимого движка MLX."))
                } else if catalog.hasPowerMode {
                    Button(text("Check memory", "Проверить память")) { runtime.start(catalog, checkOnly: true) }
                        .disabled(!runtime.canStart(catalog))
                } else if !catalog.mlx && runtime.metalHelper(catalog) == nil {
                    Button(text("Connect ZUN 0.1…", "Подключить ZUN 0.1…")) { runtime.chooseRuntime(catalog) }
                } else {
                    Button(catalog.mlx ? text("Check MLX", "Проверить MLX") : text("Check memory", "Проверить память")) {
                        runtime.start(catalog, checkOnly: true)
                    }
                        .disabled(!runtime.canStart(catalog))
                    Button { runtime.start(catalog) } label: {
                        Label(text("Start model", "Запустить модель"), systemImage: "play.fill")
                    }.buttonStyle(.borderedProminent).disabled(!runtime.canStart(catalog))
                }
            }
            if runtime.coolHelper(catalog) != nil && !external {
                QwenProfilePicker(runtime: runtime)
            }
            if !runtime.serverNote.isEmpty && !external {
                Text(runtime.serverNote).font(.caption).foregroundStyle(.secondary)
            }
            if !external && !catalog.hasPowerMode && !catalog.mlx && (expert || runtime.stableSwap) && runtime.helper != nil {
                Toggle(text("Stable swap · up to 512 MiB", "Swap без роста · до 512 МиБ"), isOn: $runtime.stableSwap)
                    .toggleStyle(.checkbox).font(.caption).foregroundStyle(.secondary)
            }
            if let message = catalog.message { Text(message).font(.caption).foregroundStyle(.orange) }
        }.font(.callout).padding(.horizontal, 8)
    }

    private func metalAction(_ op: String, _ parameters: [String:Any] = [:]) {
        guard !changingMetal, !runtime.asking else { return }
        if metal == nil { WorkspaceChat.shared.open(warmup: op == "warmup"); return }
        runMetalCommand { _ = try await WorkspaceChat.shared.control(op, parameters: parameters) }
    }

    private func runMetalCommand(_ command: @escaping @MainActor () async throws -> Void) {
        changingMetal = true
        runtime.problem = ""
        Task {
            defer { changingMetal = false }
            do { try await command() }
            catch { runtime.problem = "Не удалось выполнить команду. Проверьте состояние модели." }
            metal = try? await WorkspaceChat.shared.snapshot()
        }
    }

    private var modelChoices: [LauncherModel] {
        var choices: [LauncherModel] = []
        if hasWorkspace {
            choices.append(LauncherModel(id: "workspace", name: "Qwen4 35B · A3B",
                                         engine: metal == nil && workspacePreference == "auto" ? "Workspace · " + text("Auto", "Авто") : workspaceEngine.detail,
                                         symbol: "cpu", selected: catalog.optimized, required: metal?.launchMemory?.required) {
                WorkspaceChat.shared.open()
            })
        }
        for file in catalog.ggufs {
            let allocation = runtime.allocation(for: file, available: launcherRAM)
            let required = file.budget(context: allocation.tokens) + allocation.cache.bytes
            choices.append(LauncherModel(id: "gguf:" + file.id, name: file.title,
                                         engine: "GGUF · \(allocation.tokens / 1024)K",
                                         symbol: file.daily ? "photo" : "cube",
                                         selected: !catalog.optimized && catalog.gguf?.id == file.id,
                                         required: required) { catalog.selectGGUF(file) })
        }
        func add(_ name: String, _ title: String, _ engine: String, server: Bool, required: Int64? = nil) {
            guard catalog.models.contains(where: { $0.name == name && $0.missing.isEmpty }) else { return }
            let selected = !catalog.optimized && catalog.gguf == nil && catalog.selection == name && catalog.serverMode == server
            choices.append(LauncherModel(id: engine + ":" + name, name: title, engine: engine, symbol: "cpu",
                                         selected: selected, required: required) { catalog.select(name, server: server) })
        }
        for name in Mirai.names where !hasWorkspace || name != Runtime.models[1] {
            add(name, name == Runtime.models[1] ? "Qwen4 35B A3B · Uncensored" : name,
                "ZUN Metal · \(runtime.miraiWindow.title)", server: true, required: Mirai.minimumAvailable)
        }
        for name in catalog.indexed where !Mirai.names.contains(name) && name != MLXChat.museQAD {
            add(name, name, "MLX β · Safetensors", server: true)
        }
        add(Runtime.models[0], "Inkling Mini · ZUN Q4", text("Local server", "Локальный сервер"), server: true)
        add(Runtime.models[0], "Inkling Mini · ZUN Q4", text("Built-in · Alpha", "Встроенное ядро · Альфа"), server: false)
        add(InklingSource.folder, "Inkling Mini · M", text("Built-in · Alpha", "Встроенное ядро · Альфа"), server: false)
        return choices.filter(\.selected) + choices.filter { !$0.selected }
    }

    private func submit() {
        guard canSend else { return }
        if ended { search = ""; focused = true }
        runtime.submitDraft(catalog)
    }

    private var sendTitle: String {
        if runtime.asking { return text("Stop", "Остановить") }
        if catalog.serverMode && !external { return text("Start and send", "Запустить и отправить") }
        return text("Send", "Отправить")
    }

    @discardableResult private func attach(_ urls: [URL]) -> Bool {
        guard !runtime.asking, !voice.active, runtime.pendingQuestion == nil, !reviewingText, reviewFiles.isEmpty,
              let url = urls.first, urls.allSatisfy(\.isFileURL) else { return false }
        attachmentError = ""
        guard urls.count <= DocumentExcerpts.fileLimit else {
            attachmentError = text("Choose up to eight documents at once.", "Выберите до восьми документов за раз.")
            return false
        }
        if urls.contains(where: { photoFormats.contains($0.pathExtension.lowercased()) }) {
            guard urls.count == 1, runtime.photo == nil else {
                attachmentError = text("Add one photo at a time. Remove the current photo to replace it.",
                                       "Добавляйте фото по одному. Для замены уберите текущее фото.")
                return false
            }
            guard catalog.optimized || catalog.gguf?.daily == true else {
                attachmentError = text("Choose a model with image support.", "Выберите модель с поддержкой изображений.")
                return false
            }
            do {
                runtime.photo = try ChatPhoto(url: url, selection: catalog.selectionID)
                focused = true
                if runtime.lookupMode == .once { runtime.lookupMode = .off }
            }
            catch { attachmentError = text("Cannot read image (32 MB maximum).", "Не удалось открыть изображение (до 32 МБ).") }
            return attachmentError.isEmpty
        }
        if urls.count > 1 || url.pathExtension.lowercased() == "pdf" { reviewFiles = urls; return true }
        do {
            attachment = try ChatStorage.readText(url)
            reviewingText = true
        }
        catch CocoaError.fileReadTooLarge { reviewFiles = urls }
        catch {
            attachmentError = text("Choose a local PDF or UTF-8 file: TXT, MD, CSV, Swift, Rust or Python.",
                                   "Выберите локальный PDF или файл UTF-8: TXT, MD, CSV, Swift, Rust или Python.")
        }
        return attachmentError.isEmpty
    }

    private var placeholder: String {
        switch (runtime.photo != nil, runtime.pendingExcerpt != nil) {
        case (true, true): return text("Ask about the attachments…", "Спросите о вложениях…")
        case (true, false): return text("Ask about the image…", "Спросите об изображении…")
        case (false, true): return text("Ask about the text…", "Спросите о тексте…")
        case (false, false): return text("Message ZUN…", "Напишите ZUN…")
        }
    }

    private func reasoningMenu(muse: Bool) -> some View {
        let selection = runtime.usingFermion ? $runtime.fermionEffort :
            (muse ? $runtime.museEffort : catalog.mirai ? $runtime.miraiEffort : $runtime.effort)
        let title = text("Reasoning", "Рассуждения")
        let levels: [(id: String, name: String)] = [
            ("default", text("Auto", "Авто")), ("disabled", text("Off", "Выкл.")),
            ("low", text("Low", "Низкий")), ("medium", text("Medium", "Средний")),
            ("high", text("High", "Высокий")), ("xhigh", text("Extra high", "Максимальный"))
        ]
        let choices = levels.filter { level in
            if muse { return level.id != "disabled" && level.id != "default" }
            if runtime.usingFermion || catalog.mirai { return WorkspaceEngine.efforts.contains(level.id) }
            return level.id != "xhigh"
        }
        let current = choices.first { $0.id == selection.wrappedValue }?.name ?? title
        return Menu {
            Picker(title, selection: selection) {
                ForEach(choices, id: \.id) { level in Text(level.name).tag(level.id) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            if catalog.hasPowerMode {
                Image(systemName: "brain").frame(width: 38, height: 38)
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "brain")
                    Text(current).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }.frame(minHeight: 28)
            }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .frame(width: catalog.hasPowerMode ? 38 : nil, height: catalog.hasPowerMode ? 38 : nil)
        .background(.primary.opacity(catalog.hasPowerMode ? 0.045 : 0), in: Circle())
        .accessibilityLabel(title).accessibilityValue(current).help("\(title): \(current)")
        .disabled(runtime.asking || runtime.pendingQuestion != nil)
    }

    private var photoFormats: [String] { ["jpeg", "jpg", "png", "heic", "heif", "webp"] }

    private func pickAttachment(photoOnly: Bool) {
        guard !runtime.asking, runtime.pendingQuestion == nil else { return }
        let picker = NSOpenPanel()
        if photoOnly { picker.allowedContentTypes = photoFormats.compactMap { UTType(filenameExtension: $0) } }
        picker.allowsMultipleSelection = !photoOnly
        if picker.runModal() == .OK { attach(picker.urls) }
    }

    private var attachmentControl: some View {
        let photos = catalog.optimized || catalog.gguf?.daily == true
        let title = photos ? text("Attach photo, PDF or text", "Прикрепить фото, PDF или текст") :
            text("Insert PDF or text", "Вставить PDF или текст")
        let plus = ChatGlyph(.plus).frame(width: 38, height: 38).contentShape(Circle())
        return Group {
            if photos {
                Menu {
                    Button { pickAttachment(photoOnly: true) } label: {
                        Label(text("Photo", "Фото"), systemImage: "photo")
                    }.disabled(runtime.photo != nil)
                    Button { pickAttachment(photoOnly: false) } label: {
                        Label(text("Files", "Файлы"), systemImage: "paperclip")
                    }
                } label: { plus }
                    .menuStyle(.button).menuIndicator(.hidden)
            } else {
                Button { pickAttachment(photoOnly: false) } label: { plus }
            }
        }.buttonStyle(ComposerCircle()).help(title).accessibilityLabel(title)
            .disabled(runtime.asking || runtime.pendingQuestion != nil)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 13) {
            if runtime.editing != nil {
                HStack {
                    Label("Изменение вопроса · новая ветка", systemImage: "arrow.triangle.branch")
                    Spacer()
                    Button("Отмена") { runtime.cancelEdit(); focused = true }
                }.font(.chat(12)).foregroundStyle(.secondary).padding(.horizontal, 10)
            }
            if !busy && (runtime.photo != nil || runtime.pendingExcerpt != nil) {
                HStack(spacing: 8) {
                    if let photo = runtime.photo {
                        DraftAttachment(photo: photo, excerpt: nil) {
                            runtime.photo = nil
                            attachmentError = ""
                            focused = true
                        }
                    }
                    if let excerpt = runtime.pendingExcerpt {
                        DraftAttachment(photo: nil, excerpt: excerpt) {
                            runtime.removeExcerpt()
                            focused = true
                        }
                    }
                }.disabled(runtime.pendingQuestion != nil || voice.active)
                    .padding(.horizontal, 6).padding(.top, 5).transition(lift)
            }
            if voice.active {
                DictationBar(voice: voice).transition(lift)
            } else {
            ComposerLayout(expanded: empty || runtime.editing != nil || runtime.photo != nil || runtime.pendingExcerpt != nil || (!busy && runtime.composerQuestion.contains("\n"))) {
            TextField("", text: busy ? .constant("") : $runtime.composerQuestion, axis: .vertical)
                .lineLimit(1...7).textFieldStyle(.plain).font(.chat(16))
                .accessibilityLabel(text("Message to ZUN", "Сообщение для ZUN"))
                .accessibilityHint(placeholder)
                .overlay(alignment: .leading) {
                    if runtime.composerQuestion.isEmpty && !busy {
                        Text(placeholder)
                            .font(.chat(16)).lineLimit(1)
                            .foregroundStyle(neutral(166, 96))
                            .padding(.leading, 3).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .focused($focused).disabled(runtime.asking || runtime.pendingQuestion != nil)
                .onKeyPress(.return, phases: .down) { key in
                    if (catalog.optimized || external || catalog.serverMode) && key.modifiers.contains(.shift) { return .ignored }
                    submit()
                    return .handled
                }.padding(.horizontal, 4)
            HStack(spacing: 4) {
                attachmentControl
                if empty {
                    Menu {
                        suggestion("text.alignleft", text("Summarize", "Сократить текст"),
                                   text("Summarize the main points of this text:\n", "Кратко изложи главное в этом тексте:\n"))
                        suggestion("lightbulb", text("Brainstorm", "Найти идеи"),
                                   text("Suggest five ideas for ", "Предложи пять идей для "))
                        suggestion("list.bullet", text("Make a plan", "Составить план"),
                                   text("Help me make a step-by-step plan for ", "Помоги составить пошаговый план для "))
                    } label: {
                        Image(systemName: "wand.and.stars").frame(width: 30, height: 38)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(text("Draft templates", "Шаблоны вопросов"))
                        .help(text("Draft templates", "Шаблоны вопросов"))
                }
            }
            HStack(spacing: 5) {
                let dictate = text("Dictate message", "Надиктовать сообщение")
                Button {
                    speech.stop()
                    focused = false
                    voice.start { value in
                        let space = runtime.composerQuestion.last?.isWhitespace == false ? " " : ""
                        runtime.composerQuestion += space + value
                        focused = true
                    }
                } label: {
                    ChatGlyph(.mic).frame(width: 38, height: 38).contentShape(Circle())
                }.buttonStyle(ComposerCircle()).help(dictate).accessibilityLabel(dictate)
                    .disabled(runtime.asking || runtime.pendingQuestion != nil)
                if expert && !catalog.optimized && !catalog.serverMode && !external && runtime.local == nil && !ended {
                    icon("checkmark.shield", text("Check without GPU", "Проверить без GPU")) {
                        inspectorTab = .session
                        inspector = true
                        runtime.sendLocal(catalog, check: true)
                    }.disabled(!canSend)
                }
                if catalog.busy || runtime.local?.checking == true { ProgressView().controlSize(.small) }
                if catalog.optimized {
                    Menu {
                        Text("Поиск ZUN · только текущий вопрос до 400 символов")
                        Picker("Поиск в интернете", selection: $runtime.lookupMode) {
                            ForEach(WebLookup.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.inline)
                    } label: {
                        ChatGlyph(.globe)
                            .foregroundStyle(runtime.lookupMode == .off ? Color.secondary : accent)
                            .overlay(alignment: .topTrailing) {
                                if runtime.lookupMode == .auto { Circle().fill(accent).frame(width: 5, height: 5) }
                            }
                            .frame(width: 38, height: 38).background(.primary.opacity(0.045), in: Circle())
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .disabled(runtime.asking || runtime.importedText || runtime.photo != nil)
                        .help("Поиск ZUN · " + runtime.lookupMode.title)
                        .accessibilityLabel("Поиск в интернете · " + runtime.lookupMode.title)
                    if let metal {
                        WorkspaceEngineMenu(state: metal, action: metalAction)
                            .disabled(changingMetal || runtime.asking || route.memoryWait != nil)
                    }
                } else if runtime.usingFermion {
                    if runtime.ready { reasoningMenu(muse: false) }
                } else if catalog.hasPowerMode {
                    PowerModeMenu(runtime: runtime, catalog: catalog)
                    if catalog.gguf?.museGlimmer == true { reasoningMenu(muse: true) }
                    if catalog.mirai { reasoningMenu(muse: false) }
                } else if (external || catalog.serverMode) && catalog.gguf == nil && !catalog.mlx {
                    reasoningMenu(muse: false)
                }
                Button {
                    if runtime.asking { runtime.cancelAnswer() } else { submit() }
                } label: {
                    ChatGlyph(runtime.asking ? .stop : .send).frame(width: 38, height: 38)
                }.buttonStyle(ComposerAction(fill: accent)).disabled(!runtime.asking && !canSend)
                    .accessibilityLabel(sendTitle)
                    .help(sendTitle)
            }
            }
            }
        }.padding(8)
            .background {
                Button {
                    searchingChats = false
                    focused = true
                } label: {
                    RoundedRectangle(cornerRadius: 24, style: .continuous).fill(elevated)
                }
                .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
                .allowsHitTesting(!voice.active && !runtime.asking && runtime.pendingQuestion == nil)
        }
            .animation(motion, value: voice.active)
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(dropTarget ? accent : focused ? neutral(145, 118) : .clear, lineWidth: dropTarget ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .dropDestination(for: URL.self) { urls, _ in attach(urls) } isTargeted: { dropTarget = $0 && !busy && !voice.active }
            .animation(motion, value: dropTarget)
            .animation(motion, value: runtime.pendingExcerpt != nil)
            .animation(motion, value: runtime.photo != nil)
            .animation(motion, value: runtime.composerQuestion.contains("\n"))
            .animation(motion, value: focused)
            .animation(motion, value: canSend)
            .animation(motion, value: runtime.asking)
    }

    private var details: some View {
        VStack(spacing: 0) {
            HStack {
                Text(text("Session", "Сеанс")).font(.chat(16, weight: .semibold))
                Spacer()
                icon("xmark", text("Hide", "Скрыть")) { inspector = false }
            }.frame(height: 60)
            Picker(text("Chat panel", "Панель чата"), selection: $inspectorTab) {
                Text(text("Overview", "Обзор")).tag(InspectorTab.session)
                Text(text("Profile", "Профиль")).tag(InspectorTab.profile)
                Text(text("Reply", "Ответ")).tag(InspectorTab.activity)
            }.labelsHidden().pickerStyle(.segmented).padding(.bottom, 12)
            ScrollView {
                inspectorContent.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
            }.id(inspectorTab)
        }.padding(.horizontal, 18)
    }

    private func sectionTitle(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol).font(.chat(13, weight: .medium)).foregroundStyle(neutral(168, 98))
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 24) {
            if archive == nil {
                VStack(alignment: .leading, spacing: 9) {
                    sectionTitle(text("Model", "Модель"), "cube")
                    Button { inspectorTab = .profile } label: {
                        HStack {
                            Text(model).font(.chat(15, weight: .semibold)).multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if catalog.optimized {
                        if let metal {
                            Text(metal.status)
                            if metal.supports(workspaceEngine) {
                                Text(workspaceEngine.detail).foregroundStyle(neutral(168, 98))
                                Text(metal.contextLabel)
                            }
                        } else {
                            Text(text("Workspace · No data", "Workspace · Нет данных")).foregroundStyle(neutral(168, 98))
                        }
                    } else if catalog.mirai {
                        Text("Metal · DFlash")
                        LabeledContent(text("Context", "Контекст"), value: runtime.miraiWindow == .standard ? "128K" : "256K · beta")
                    }
                }
            } else {
                sectionTitle(text("Saved chat", "Сохранённый чат"), "archivebox")
            }
            if let info = messages.last(where: { $0.role == "assistant" })?.info, !info.rows.isEmpty {
                lastAnswer(info)
            }
            if archive == nil {
                DisclosureGroup(text("Session totals", "За весь сеанс")) {
                    sessionTotals.padding(.top, 8)
                }
            }
            Button { route.selectedProject = preferredProject; route.projectsOpen = true } label: {
                Label(text("Projects", "Проекты"), systemImage: "folder")
            }.buttonStyle(.plain)
        }.font(.chat(13)).monospacedDigit()
    }

    private func lastAnswer(_ info: AnswerInfo) -> some View {
        let details = info.rows(includingSummary: false)
        return VStack(alignment: .leading, spacing: 10) {
            sectionTitle(text("Last answer", "Последний ответ"), "chart.bar")
            if let rate = info.rate {
                VStack(alignment: .leading, spacing: 3) {
                    Text(info.rateText(rate)).font(.chat(21, weight: .semibold))
                    if info.rateEstimated == true {
                        Text(text("Estimated speed", "Оценка скорости"))
                            .font(.chat(12)).foregroundStyle(neutral(168, 98))
                    }
                }.accessibilityElement(children: .combine)
            }
            if let first = info.first {
                LabeledContent(text("First text", "До первого текста"), value: info.duration(first))
            }
            if let seconds = info.seconds {
                LabeledContent(text("Total time", "Общее время"), value: info.duration(seconds))
            }
            if let output = info.output {
                LabeledContent(text("Output tokens", "Токенов в ответе"), value: output.formatted())
            }
            if !details.isEmpty {
                DisclosureGroup(text("Details", "Подробности")) {
                    ForEach(details, id: \.label) { row in
                        LabeledContent(row.label, value: row.value).padding(.top, 5)
                    }
                }
            }
        }
    }

    private var sessionTotals: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent(text("Requests", "Запросы"), value: "\(runtime.session.requests)")
            LabeledContent(text("Input tokens", "Входные токены"), value: "\(runtime.session.prompt)")
            if runtime.session.cached > 0 {
                LabeledContent(text("Reused tokens", "Токенов из кеша"), value: "\(runtime.session.cached)")
            }
            if let peak = runtime.sessionGPUPeak {
                LabeledContent(text("GPU peak", "Пик GPU"), value: peak.formatted(.number.precision(.fractionLength(1))) + " °C")
            }
            LabeledContent(text("Output tokens", "Выходные токены"), value: "\(runtime.session.generated)")
        }
    }

    private var inspectorContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if inspectorTab == .activity {
                ChatActivity(runtime: runtime, archive: archive)
            } else if inspectorTab == .session {
                overview
                if archive == nil && !runtime.localNote.isEmpty { Text(runtime.localNote).textSelection(.enabled) }
                if archive == nil && !runtime.turnMetrics.isEmpty {
                    DisclosureGroup(text("Runtime metrics", "Показатели движка")) {
                        ForEach(runtime.turnMetrics) { row in
                            LabeledContent(row.label) { Text(row.value).monospacedDigit() }
                        }
                    }
                }
            } else {
                Label(model, systemImage: "cube").font(.headline)
                if catalog.optimized {
                    if let metal {
                        WorkspaceEngineMenu(state: metal, action: metalAction, expanded: true)
                            .disabled(runtime.asking || changingMetal || route.memoryWait != nil)
                        if let reason = metal.shortNotice {
                            Label(reason, systemImage: "exclamationmark.circle").font(.chat(12))
                        }
                    } else {
                        Text(text("Workspace · No data", "Workspace · Нет данных")).foregroundStyle(neutral(168, 98))
                    }
                    DisclosureGroup(text("Capabilities", "Возможности")) {
                        VStack(alignment: .leading, spacing: 9) {
                            Label(text("Text, code and translation", "Текст, код и перевод"), systemImage: "text.alignleft")
                            Label(text("Photos and screenshots · beta", "Фото и скриншоты · бета"), systemImage: "photo")
                            Text(text("One image per question. Attach it again to repeat the analysis.",
                                      "Одно изображение на вопрос. Для повторного анализа прикрепите его снова."))
                            Label(text("macOS dictation and speech", "Диктовка и озвучка macOS"), systemImage: "speaker.wave.2")
                            Text(text("Audio files, video and image generation are unavailable.",
                                      "Аудиофайлы, видео и генерация изображений недоступны."))
                        }.font(.callout).foregroundStyle(.secondary).padding(.top, 6)
                    }
                    Button(text("Control Center", "Центр управления")) { show(.workspace) }
                } else if external || catalog.serverMode {
                    if !expert && !external && runtime.canStart(catalog) {
                        Button(text("Check memory", "Проверить память")) { runtime.start(catalog, checkOnly: true) }
                        Button(text("Start without sending", "Запустить без отправки")) { runtime.start(catalog) }
                    }
                    if catalog.mirai {
                        Label("Metal · DFlash", systemImage: "cpu")
                        Picker(text("Context", "Контекст"), selection: Binding(
                            get: { runtime.miraiWindow }, set: { runtime.selectMiraiWindow($0) }
                        )) {
                            Text("128K").tag(Mirai.Window.standard)
                            Text("256K · beta").tag(Mirai.Window.extended)
                        }.disabled(runtime.child != nil || runtime.asking || route.memoryWait != nil)
                        Text(text("Choose before launch. Long prompts need more memory.",
                                  "Выберите до запуска. Длинные запросы требуют больше памяти."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if catalog.mlx {
                        Text(text("MLX · 4K · local process", "MLX · 4K · локальный процесс"))
                    } else if let file = catalog.gguf {
                        LaunchControls(model: file, runtime: runtime, previewRAM: $previewRAM)
                    } else {
                        Picker(text("Mode", "Режим"), selection: $runtime.profile) {
                            ForEach(Runtime.profiles, id: \.self) { Text($0.capitalized).tag($0) }
                        }.disabled(runtime.child != nil)
                    }
                    if !catalog.hasPowerMode && !catalog.mlx {
                        Toggle(text("Stable swap", "Swap без роста"), isOn: $runtime.stableSwap)
                            .toggleStyle(.switch).disabled(runtime.child != nil)
                        Text(text("Until ZUN quits. Up to 512 MiB, stop on any increase.",
                                  "До выхода из ZUN. До 512 МиБ, остановка при любом росте."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Stepper(text("Tokens: ", "Токены: ") + "\(runtime.limit)", value: $runtime.limit,
                            in: 64...1024, step: 64).disabled(runtime.asking)
                    Button(text("Server settings…", "Настройки сервера…")) { show(.server) }
                } else {
                    Toggle(text("Paired prefill · beta", "Парный ввод · бета"), isOn: $runtime.paired)
                        .toggleStyle(.switch).disabled(runtime.child != nil)
                        .help(text("Process two known input tokens per router wait.",
                                   "Обрабатывать по два входных токена за одно ожидание маршрутизатора."))
                    Toggle(text("Thinking · beta", "Размышления · бета"), isOn: $runtime.localThinking)
                        .toggleStyle(.switch).disabled(runtime.child != nil)
                    if runtime.localThinking {
                        Text(text("One question. 64 tokens shared by reasoning, answer and markers.",
                                  "Один вопрос. 64 токена на размышления, ответ и маркеры вместе."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else { VStack(alignment: .leading, spacing: 6) {
                        Text(text("Reply limit · tokens", "Лимит ответа · токены"))
                        Picker(text("Reply limit", "Лимит ответа"), selection: $runtime.localLimit) {
                            ForEach([8, 16, 32, 64], id: \.self) { Text("\($0)").tag($0) }
                        }.labelsHidden().pickerStyle(.segmented).disabled(runtime.child != nil)
                        Text(text("Includes end markers.", "Включая маркеры конца ответа."))
                            .font(.caption).foregroundStyle(.secondary)
                    } }
                    Toggle(text("Stable swap", "Swap без роста"), isOn: $runtime.stableSwap)
                        .toggleStyle(.switch).disabled(runtime.child != nil)
                    Text(text("Until ZUN quits. Up to 512 MiB after five stable readings. Any increase stops generation.",
                              "До выхода из ZUN. До 512 МиБ после пяти стабильных замеров. Любой рост остановит генерацию."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(text("Check without GPU", "Проверить без GPU")) {
                        inspectorTab = .session
                        runtime.sendLocal(catalog, check: true)
                    }.disabled(!canSend || ended || runtime.local != nil || archive != nil)
                }
            }
            Spacer()
            Button(text("ZUN settings…", "Настройки ZUN…")) { show(.status) }.buttonStyle(.link)
        }
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 18) {
            if route.page == .privacy {
                preferenceSection(text("Local storage", "Хранение на Mac"), "internaldrive") { historyPreferences }
                preferenceSection(text("Browser access", "Доступ из браузера"), "globe") { browserPreferences }
                preferenceSection(text("Import & export", "Импорт и экспорт"), "arrow.left.arrow.right") { transferPreferences }
            } else {
                preferenceSection(text("Interface & shortcuts", "Интерфейс и клавиши"), "macwindow") { interfacePreferences }
                preferenceSection(text("Model behavior", "Работа модели"), "cpu") { modelPreferences }
            }
        }.font(.chat(13)).toggleStyle(.switch).controlSize(.small)
            .padding(.horizontal, 22).padding(.bottom, 22).frame(maxWidth: 800, alignment: .leading)
    }

    private func preferenceSection<Content: View>(_ title: String, _ symbol: String,
                                                   @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.chat(15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            content()
        }.padding(.vertical, 4)
    }

    private var interfacePreferences: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent(text("Theme", "Тема")) {
                Picker(text("Theme", "Тема"), selection: $theme) {
                    Text(text("System", "Системная")).tag("system")
                    Text(text("Light", "Светлая")).tag("light")
                    Text(text("Dark", "Тёмная")).tag("dark")
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 288)
            }
            Toggle(isOn: Binding(get: { showInDock }, set: { visible in
                       if DockVisibility.apply(visible) { showInDock = visible }
                       else { NSSound.beep() }
                   })) {
                Text(text("Show ZUN in the Dock", "Показывать ZUN в Dock")).frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(text("When hidden, open ZUN from the menu bar fox. ZUN also disappears from ⌘Tab.",
                      "Если скрыть значок, ZUN исчезнет и из ⌘Tab. Открыть чат можно через лисёнка в строке меню."))
                .font(.chat(12)).foregroundStyle(neutral(174, 92)).fixedSize(horizontal: false, vertical: true)
            QuickPreference()
        }
    }

    private var browserPreferences: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $browserHistory) {
                Text(text("Show chat history in the browser", "Показывать историю чатов в браузере")).frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(browserHistory ?
                 text("Connected ZUN tabs can list and reopen chats, including imports, even when local saving is off.",
                      "Вкладки ZUN видят список чатов и могут открывать переписки, включая импортированные, даже если сохранение на Mac выключено.") :
                 text("Connected ZUN tabs still show the current chat, but cannot browse history.",
                      "Вкладки ZUN по-прежнему показывают текущий чат, но не дают просматривать историю."))
                .font(.chat(12)).foregroundStyle(neutral(174, 92)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var historyPreferences: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { runtime.storesHistory }, set: { enabled in
                       if enabled { confirmStorage = true } else { runtime.storeHistory(false) }
                   })) {
                Text(text("Save chats on this Mac", "Сохранять чаты на этом Mac")).frame(maxWidth: .infinity, alignment: .leading)
            }
                .alert(text("Save all chats?", "Сохранить все чаты?"), isPresented: $confirmStorage) {
                    Button(text("Save", "Сохранить")) { runtime.storeHistory(true) }
                    Button(text("Cancel", "Отменить"), role: .cancel) {}
                } message: {
                    Text(text("Includes imported chats and conversations from this session while saving was off. Plain text, not encrypted.",
                              "Включая импорт и разговоры этой сессии, когда запись была выключена. Данные не шифруются."))
                }
            Text(runtime.storesHistory ?
                 text("ZUN saves chats and imports without reasoning in an unencrypted JSON file (up to 8 MiB). Turning this off keeps the file.",
                      "ZUN сохраняет чаты и импортированные переписки без рассуждений в JSON без шифрования, до 8 МиБ. При отключении файл останется.") :
                 text("ZUN does not automatically save new messages. Previously saved chats remain on disk.",
                      "ZUN не сохраняет новые сообщения автоматически. Ранее сохранённые чаты остаются на диске."))
                .font(.chat(12)).foregroundStyle(neutral(174, 92)).fixedSize(horizontal: false, vertical: true)
            if !runtime.historyWarning.isEmpty { Text(runtime.historyWarning).foregroundStyle(.orange) }
            if runtime.storesHistory {
                Button(text("Show folder", "Показать папку")) { NSWorkspace.shared.open(ChatStorage.folder) }
            }
        }
    }

    private var transferPreferences: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { transfer(importing: true) } label: {
                    Label(text("Import…", "Импорт…"), systemImage: "square.and.arrow.down")
                }
                Button { transfer(importing: false) } label: {
                    Label(text("Export…", "Экспорт…"), systemImage: "square.and.arrow.up")
                }.disabled(runtime.history.isEmpty && runtime.messages.isEmpty)
            }
            if !transferError.isEmpty { Text(transferError).foregroundStyle(.orange) }
        }
    }

    private var modelPreferences: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !catalog.optimized {
                if catalog.hasPowerMode {
                    LabeledContent(text("Mode", "Режим")) { PowerModeMenu(runtime: runtime, catalog: catalog) }
                    if let choice = runtime.launchChoice {
                        Text(text("Auto at launch: ", "Авто при запуске: ") + choice.mode.compactTitle + " · " + choice.reason)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent(text("Unload idle model", "Выгрузка при простое")) {
                    Picker(text("Unload idle model", "Выгрузка при простое"), selection: $idle) {
                        Text(text("Never", "Никогда")).tag(0)
                        ForEach([5, 15, 30, 60], id: \.self) { n in Text("\(n) " + text("min", "мин")).tag(n) }
                    }.labelsHidden().help(text("Only for GGUF, Qwen4 and MLX models started by ZUN.", "Только для моделей GGUF, Qwen4 и MLX, запущенных в ZUN."))
                }
            }
            Toggle(isOn: $expert) {
                Text(text("Expert controls", "Экспертные настройки")).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

}

struct LaunchControls: View {
    let model: GGUFModel
    @ObservedObject var runtime: Runtime
    @Binding var previewRAM: Int64?
    @AppStorage("studioExpert") private var expert = false

    var body: some View {
        let options = runtime.options(for: model)
        let locked = runtime.child != nil || runtime.asking || runtime.pendingQuestion != nil
        return VStack(alignment: .leading, spacing: 6) {
            if model.contexts.count > 1 {
                Picker(text("Context", "Контекст"), selection: Binding(
                    get: { runtime.options(for: model).context },
                    set: { runtime.chooseContext($0, for: model) }
                )) {
                    Text(text("Auto", "Авто")).tag(nil as Int?)
                    ForEach(model.contexts, id: \.self) { size in Text("\(size / 1024)K").tag(Optional(size)) }
                }.disabled(locked)
            } else {
                Text(model.daily ? "Qwen3.5 · 8K · Vision" : "GGUF · 4K")
            }
            Picker(text("Extra RAM cache", "Доп. кеш в ОЗУ"), selection: Binding(
                get: { runtime.options(for: model).cache },
                set: { runtime.chooseCache($0, for: model) }
            )) {
                Text(text("Auto", "Авто")).tag(nil as GGUFModel.Cache?)
                ForEach(GGUFModel.Cache.allCases, id: \.self) { cache in
                    Text(cache == .off ? text("Off", "Выкл.") : "\(cache.rawValue)" + text(" MiB", " МиБ")).tag(Optional(cache))
                }
            }.disabled(locked)
            Text(locked ? text("Stop the model to change these settings.", "Для изменения настроек остановите модель.")
                 : text("Extra prompt cache is cleared when the server stops.",
                        "Дополнительный кеш запросов очищается при остановке сервера."))
                .font(.caption).foregroundStyle(.secondary)
            Group {
                let free = previewRAM
                let (tokens, cache) = runtime.allocation(for: model, available: free)
                let required = model.budget(context: tokens) + cache.bytes
                let extra = model.budget(context: tokens) - GGUFModel.budget(model.size)
                HStack {
                    Label("\(tokens / 1024)K", systemImage: "text.alignleft")
                    Spacer()
                    Text("RAM ≈ \(memory(required))").monospacedDigit()
                }.font(.callout.weight(.medium))
                if options.cache == nil {
                    let size = cache == .off ? text("Off", "Выкл.") : "\(cache.rawValue)" + text(" MiB", " МиБ")
                    let known = runtime.ready || (!locked && free != nil)
                    LabeledContent(text("Auto cache", "Автокеш"), value: known ? size : "—")
                        .font(.caption).monospacedDigit()
                        .help(text("Keeps the context and leaves 1 GiB spare before adding cache.",
                                   "Сохраняет контекст и добавляет кеш только при запасе от 1 ГиБ сверх него."))
                }
                if !locked, let free {
                    ProgressView(value: Double(min(free, required)), total: Double(required))
                        .tint(required > free ? .orange : .green)
                        .accessibilityLabel(text("Available memory for launch", "Доступно памяти для запуска"))
                }
                if model.supportsQ8KV, expert || options.q8KV,
                   let full = model.kvPayload(context: tokens, q8: false),
                   let compact = model.kvPayload(context: tokens, q8: true) {
                    Toggle(text("Q8_0 KV cache · experimental", "KV-кеш Q8_0 · эксперимент"), isOn: Binding(
                        get: { runtime.options(for: model).q8KV },
                        set: { runtime.chooseQ8KV($0, for: model) }
                    )).disabled(locked)
                    Text("KV ≈ FP16 \(memory(full)) · Q8_0 \(memory(compact))")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    if options.q8KV {
                        Text(text("May affect replies. Launch checks still use the FP16 budget.",
                                  "Может влиять на ответы. Для запуска по-прежнему нужен запас как для FP16."))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } else if extra > 0 && !model.daily {
                    Text("+\(memory(extra))" + text(" KV vs 4K", " для KV сверх 4K"))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !locked, let free, required > free {
                    Text(text("Short by ", "Не хватает ") + memory(required - free))
                        .font(.caption).foregroundStyle(.orange)
                } else if !locked && options.context == nil {
                    Text(text("Auto checks free RAM again at launch.", "Авто повторно проверит память при запуске."))
                        .font(.caption).foregroundStyle(.secondary)
                } else if !locked, let free {
                    Text(text("Estimated headroom: ", "Расчётный запас: ") + memory(free - required))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !locked, let suggestion = model.cacheSuggestion(options, available: free) {
                    let size = "\(suggestion.tokens / 1024)K"
                    let limit = "\(suggestion.cache.rawValue)" + text(" MiB", " МиБ")
                    Text(tokens < suggestion.tokens
                         ? text("A smaller cache allows \(size) in Auto.", "С меньшим кешем «Авто» выберет \(size).")
                         : text("A smaller cache fits \(size) in RAM.", "С меньшим кешем \(size) поместится в память."))
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Button(suggestion.cache == .off
                           ? text("Turn off extra cache", "Выключить доп. кеш")
                           : text("Reduce cache to \(limit)", "Уменьшить кеш до \(limit)")) {
                        let latest = runtime.options(for: model)
                        let available = estimatedFreeRAM()
                        previewRAM = available
                        guard let check = model.cacheSuggestion(latest, available: available),
                              check.cache == suggestion.cache, check.tokens == suggestion.tokens else { return }
                        runtime.chooseCache(check.cache, for: model)
                    }.controlSize(.small)
                }
            }
        }
    }

}

extension ChatWindow {
    private func transfer(importing: Bool) {
        transferError = ""
        do {
            if importing {
                let picker = NSOpenPanel()
                picker.allowedContentTypes = [.json]
                guard picker.runModal() == .OK, let url = picker.url else { return }
                let data = try ChatStorage.readFile(url, limit: ChatStorage.maximum)
                let records = try ChatStorage.decode(data)
                guard !records.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                _ = try ChatStorage.encode(records + runtime.exportable)
                runtime.history.insert(contentsOf: records, at: 0)
                archive = records.first
                sidebar = true
                search = ""
                show(.chat)
            } else {
                let picker = NSSavePanel()
                picker.allowedContentTypes = [.json]
                picker.nameFieldStringValue = "ZUN Chats.json"
                guard picker.runModal() == .OK, let url = picker.url else { return }
                try ChatStorage.export(runtime.exportable).write(to: url, options: .atomic)
            }
        } catch { transferError = error.localizedDescription }
    }
}

private struct DraftAttachment: View {
    let photo: ChatPhoto?
    let excerpt: String?
    let remove: () -> Void
    @ViewState private var preview = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let title = photo == nil ? text("Excerpt", "Отрывок") : text("Photo", "Фото")
        let bytes = photo?.jpeg.count ?? excerpt?.utf8.count ?? 0
        let size = bytes < 1024 ? "\(bytes) " + text("B", "Б") :
            (Double(bytes) / 1024).formatted(.number.precision(.fractionLength(0...1))) + text(" KiB", " КиБ")
        let image = photo.flatMap { NSImage(data: $0.jpeg) }
        let removeTitle = photo == nil ? text("Remove excerpt", "Убрать отрывок") : text("Remove photo", "Убрать фото")
        HStack(spacing: 3) {
            Button { preview = true } label: {
                HStack(spacing: 8) {
                    if let image {
                        Image(nsImage: image).resizable().scaledToFill().frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        Image(systemName: "doc.text").font(.system(size: 18)).frame(width: 30)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.chat(13, weight: .medium))
                        Text(size).font(.chat(11)).foregroundStyle(Color(white: scheme == .dark ? 0.7 : 0.36))
                    }.lineLimit(1)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(text("Preview", "Предпросмотр"))
                .accessibilityLabel(text("Preview", "Предпросмотр") + ": " + title + ", " + size)
                #if ZUN_WORKSPACE_TEST
                .background(CanvasProbe(target: photo == nil ? .excerptPreview : .photoPreview))
                #endif
                .popover(isPresented: $preview, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(title).font(.headline)
                            Text(size).foregroundStyle(.secondary)
                            Spacer()
                            Button { preview = false } label: {
                                Text(text("Done", "Готово")).font(.chat(13, weight: .medium))
                                    .padding(.horizontal, 10).frame(height: 28)
                                    .background(.primary.opacity(0.08), in: Capsule())
                                    .contentShape(Capsule())
                            }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                                #if ZUN_WORKSPACE_TEST
                                .background(CanvasProbe(target: photo == nil ? .closeExcerpt : .closePhoto))
                                #endif
                        }
                        if let image {
                            Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 240)
                        } else if let excerpt {
                            ScrollView {
                                Text(verbatim: excerpt).font(.chat(14)).lineSpacing(4).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(maxHeight: 220)
                        }
                    }.padding(16).frame(width: 372)
                }
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                    .frame(width: 28, height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).help(removeTitle).accessibilityLabel(removeTitle)
        }.padding(5).background(Color(white: scheme == .dark ? 0.1 : 1), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct ComposerAction: ButtonStyle {
    let fill: Color
    var floating = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        let inactive = Color(white: scheme == .dark ? 0.18 : 0.9)
        let active = fill.opacity(hover ? 0.82 : 1)
        return configuration.label
            .foregroundStyle(enabled || floating ? (scheme == .dark ? Color.black : Color.white) : Color.secondary)
            .background(enabled || floating ? active : inactive, in: Circle())
            .overlay(Circle().strokeBorder(fill.opacity(floating ? 0.32 : 0), lineWidth: 1))
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed && !reduced ? 0.94 : 1)
            .animation(reduced ? nil : .easeOut(duration: 0.15), value: hover)
            .animation(reduced ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
            .onHover { hover = $0 }
    }
}

struct ComposerCircle: ButtonStyle {
    @ViewState private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(hover ? Color.primary : .secondary)
            .background(.primary.opacity(configuration.isPressed ? 0.14 : hover ? 0.10 : 0.045), in: Circle())
            .onHover { hover = $0 }
            .animation(reduced ? nil : .easeOut(duration: 0.16), value: hover)
    }
}

private struct ChatStatus: View {
    @ObservedObject var reply: LiveReply
    let snapshot: WorkspaceMenu.Snapshot
    let asking, searching, changing: Bool
    let engine: WorkspaceEngine
    let openSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var phase: String {
        if searching { return text("Finding sources", "Ищу источники") }
        if changing { return text("Preparing…", "Подготовка…") }
        if asking {
            if !reply.frame.characters.isEmpty { return text("Writing reply", "Пишу ответ") }
            if !reply.reasoning.isEmpty { return text("Reasoning", "Размышляю") }
            return snapshot.busy && !snapshot.ready ? text("Loading model", "Загрузка модели") :
                text("Waiting for reply", "Жду ответ")
        }
        return snapshot.status
    }

    var body: some View {
        let working = asking || changing || searching || snapshot.busy
        let hue: Color = working || snapshot.guard != nil || !snapshot.supports(engine) ? .orange : snapshot.ready ? .green : .secondary
        let pending = !working && snapshot.supports(engine) && snapshot.loadedEngine.map { $0 != engine } == true
        let settings = text("Model settings", "Настройки модели")
        Button(action: openSettings) {
            HStack(spacing: 7) {
                Circle().fill(hue).frame(width: 7, height: 7)
                    .overlay { Circle().stroke(hue.opacity(0.16), lineWidth: 3) }
                if pending, let loaded = snapshot.loadedEngine {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(text("Loaded: ", "В памяти: ") + loaded.title)
                        Text(text("Next: ", "Далее: ") + engine.title).foregroundStyle(.primary.opacity(0.76))
                    }
                } else {
                    Text(phase).contentTransition(reduced ? .identity : .opacity)
                }
                Image(systemName: "chevron.down").font(.caption2).accessibilityHidden(true)
            }.font(.chat(12, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 12).frame(height: pending ? 42 : 30)
                .background(hue.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .animation(reduced ? nil : .easeOut(duration: 0.18), value: phase)
            .accessibilityHint(settings)
            .help([settings, snapshot.guard ?? phase].joined(separator: "\n"))
    }
}

struct SourceCards: View {
    let sources: [LookupSource]
    @ViewState private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        let items = sources.filter { $0.url != nil }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Label(text("Sources", "Источники"), systemImage: "globe").font(.chat(13, weight: .medium))
                    Text("\(items.count)").font(.chat(11, weight: .medium)).padding(.horizontal, 6)
                        .frame(height: 18).background(.primary.opacity(0.07), in: Capsule())
                    Spacer()
                    if items.count > 2 {
                        Button(expanded ? text("Collapse", "Свернуть") : text("Show all", "Все источники")) { expanded.toggle() }
                            .buttonStyle(.plain).font(.chat(12))
                    }
                }.foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 355), spacing: 8)], spacing: 8) {
                    ForEach(Array(items.prefix(expanded ? items.count : 2).enumerated()), id: \.offset) { index, item in
                        if let url = item.url {
                            Link(destination: url) {
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack(spacing: 7) {
                                        Text("\(index + 1)").font(.chat(11, weight: .semibold)).foregroundStyle(.orange)
                                            .frame(width: 20, height: 20).background(.orange.opacity(0.12), in: Circle())
                                        Text(verbatim: url.host ?? "").font(.chat(12)).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                        Image(systemName: "arrow.up.right").font(.caption)
                                    }.foregroundStyle(.secondary)
                                    Text(verbatim: item.headline).font(.chat(13, weight: .medium))
                                        .foregroundStyle(.primary).lineLimit(2, reservesSpace: true)
                                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 15))
                                    .overlay { RoundedRectangle(cornerRadius: 15).stroke(.primary.opacity(0.09)) }
                                    .contentShape(RoundedRectangle(cornerRadius: 15))
                            }.buttonStyle(.plain).help(item.address)
                        }
                    }
                }
            }.padding(.top, 8).animation(reduced ? nil : .easeOut(duration: 0.2), value: expanded)
        }
    }
}

private struct AnswerBar: View {
    let message: Message
    let live: Bool
    let inOverview: Bool
    @ObservedObject var runtime: Runtime
    @ObservedObject var catalog: Catalog
    @ObservedObject var speech: AnswerSpeech
    let saveProject: () -> Void
    let editDocument: () -> Void
    let focus: () -> Void
    @ViewState private var details = false
    @ViewState private var branches = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private func tool(_ symbol: String, _ title: String, active: Bool = false, enabled: Bool = true,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary.opacity(active ? 1 : 0.72))
                .frame(width: 30, height: 30)
                .background(.primary.opacity(active ? 0.10 : 0), in: Circle())
                .contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle()).disabled(!enabled).opacity(enabled ? 1 : 0.4)
            .help(title).accessibilityLabel(title)
    }

    private var retryTitle: String {
        if message.info?.image == true {
            return text("Reattach the image to retry", "Для повтора прикрепите фото заново")
        }
        if runtime.asking || runtime.pendingQuestion != nil {
            return text("Wait for the current reply", "Дождитесь текущего ответа")
        }
        if !runtime.interrupted.isEmpty {
            return text("Resolve the interrupted reply first", "Сначала завершите работу с прерванным ответом")
        }
        if runtime.hasDraft {
            return text("Finish your draft before retrying", "Перед повтором завершите черновик")
        }
        return text("Retry in a new branch", "Повторить в новой ветке")
    }

    private func change(_ op: String) {
        speech.stop()
        if runtime.answerAction(op, id: message.id, catalog: catalog) { focus() }
    }

    var body: some View {
        let canEdit = live && (catalog.optimized || runtime.ready)
        let summary = canEdit ? runtime.branchSummary(of: message) : (versions: [UUID](), fork: false)
        let ids = summary.versions
        let playing = speech.current == message.id
        let info = message.info
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 1) {
                if (ids.count > 1 || summary.fork), let pos = ids.firstIndex(of: message.id) {
                    if ids.count > 1 {
                        tool("chevron.left", text("Previous version", "Предыдущая версия"),
                             enabled: pos > 0 && runtime.canBranch) { change("previous") }
                    }
                    Button { branches = true } label: {
                        HStack(spacing: 3) {
                            if ids.count > 1 {
                                Text("\(pos + 1)/\(ids.count)").font(.chat(12)).monospacedDigit()
                            } else {
                                Text(text("Branches", "Ветки")).font(.chat(12))
                            }
                            Image(systemName: "chevron.down").font(.caption2)
                        }.frame(minHeight: 28).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(text("Show branches", "Показать ветки"))
                        .accessibilityLabel(text("Show branches", "Показать ветки"))
                        .accessibilityValue(ids.count > 1 ? "\(pos + 1) / \(ids.count)" : "")
                        .popover(isPresented: $branches) {
                            BranchNavigator(answerID: message.id, runtime: runtime) { target in
                                if runtime.selectContinuation(target, from: message.id, catalog: catalog) {
                                    speech.stop()
                                    branches = false
                                    focus()
                                }
                            } close: { branches = false }
                        }
                    if ids.count > 1 {
                        tool("chevron.right", text("Next version", "Следующая версия"),
                             enabled: pos < ids.count - 1 && runtime.canBranch) { change("next") }
                    }
                }
                CopyButton(value: message.content, title: text("Copy reply", "Скопировать ответ"))
                if canEdit {
                    tool("arrow.clockwise", retryTitle, enabled: runtime.canBranch && info?.image != true) {
                        change("regenerate")
                    }
                }
                tool(playing ? "stop.fill" : "speaker.wave.2",
                     playing ? text("Stop speaking", "Остановить озвучку") : text("Read aloud", "Озвучить ответ"),
                     active: playing) {
                    speech.toggle(id: message.id, text: message.content)
                }.animation(reduced ? nil : .easeOut(duration: 0.14), value: playing)
                Menu {
                    Button(text("Append to Canvas", "Добавить в Canvas"), systemImage: "doc.text", action: editDocument)
                    Button(text("Save reply to project", "Сохранить ответ в проект"), systemImage: "folder.badge.plus", action: saveProject)
                    if canEdit {
                        Button(text("Continue in a new branch", "Продолжить в новой ветке"), systemImage: "arrow.triangle.branch") {
                            change("branch")
                        }.disabled(!runtime.canBranch)
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 30, height: 30).contentShape(Rectangle())
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(text("More actions", "Ещё действия")).help(text("More actions", "Ещё действия"))
                if !inOverview, let info, !info.summary.isEmpty {
                    Button { details.toggle() } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(info.summary, systemImage: "chart.bar").fixedSize()
                            Image(systemName: "chart.bar")
                        }.font(.chat(12)).monospacedDigit().foregroundStyle(.secondary)
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(.primary.opacity(details ? 0.09 : 0.045), in: Capsule())
                    }.buttonStyle(.plain).help(info.description)
                        .accessibilityLabel(text("Statistics: ", "Статистика: ") + info.summary)
                }
            }
            if let note = info?.contextNote {
                Label(note, systemImage: "text.badge.minus")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if details && !inOverview, let info {
                AnswerMetrics(info: info)
                    .transition(.opacity.combined(with: .offset(y: -3)))
            }
            if speech.unavailable == message.id {
                Text(text("Install a voice in macOS settings.", "Установите голос в настройках macOS."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.animation(reduced ? nil : .easeOut(duration: 0.18), value: details)
    }
}

@MainActor
private final class AnswerSpeech: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var current: UUID?
    @Published private(set) var unavailable: UUID?
    private let synthesizer = AVSpeechSynthesizer()
    private var active: AVSpeechUtterance?

    func toggle(id: UUID, text: String) {
        let wasPlaying = current == id
        stop()
        guard !wasPlaying else { return }
        let language = text.range(of: "[А-Яа-яЁё]", options: .regularExpression) == nil ? "en-US" : "ru-RU"
        guard let voice = AVSpeechSynthesisVoice(language: language) else { unavailable = id; return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        active = utterance
        current = id
        synthesizer.delegate = self
        synthesizer.speak(utterance)
    }

    func stop() {
        current = nil
        unavailable = nil
        active = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let ended = ObjectIdentifier(utterance)
        Task { @MainActor in
            if let active, ObjectIdentifier(active) == ended { self.active = nil; current = nil }
        }
    }
}

private struct SidebarHit {
    let inTitle: Bool
    let summary: String
    let highlighted: Text

    init?(title: String, messages: [Message], query: String) {
        guard !query.isEmpty else { return nil }
        let source: String
        let match: Range<String.Index>
        if let range = title.range(of: query, options: .caseInsensitive, locale: .current) {
            inTitle = true
            source = title
            match = range
        } else {
            guard let (body, range) = messages.lazy.compactMap({ message in
                message.content.range(of: query, options: .caseInsensitive, locale: .current).map { (message.content, $0) }
            }).first else { return nil }
            inTitle = false
            source = body
            match = range
        }
        // Bound the text before normalizing whitespace, even for long pasted documents.
        func compact(_ value: Substring) -> String {
            value.map { $0.isWhitespace ? " " : String($0) }.joined()
        }
        var before = source[..<match.lowerBound].suffix(13)
        if before.startIndex != source.startIndex {
            before = before.suffix(9)
            if let space = before.dropLast().firstIndex(where: \.isWhitespace) {
                before = before[before.index(after: space)...]
            }
        }
        let after = source[match.upperBound...].prefix(48)
        let prefix = (before.startIndex == source.startIndex ? "" : "…") + compact(before)
        let word = compact(source[match].prefix(48))
        let suffix = compact(after) + (after.endIndex == source.endIndex ? "" : "…")
        summary = prefix + word + suffix
        highlighted = Text(verbatim: prefix) + Text(verbatim: word).bold() + Text(verbatim: suffix)
    }
}

private struct MotionSymbol: View {
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var pass = 0

    var body: some View {
        let search = name == "magnifyingglass"
        Image(systemName: name).font(.system(size: 15, weight: .medium))
            .keyframeAnimator(initialValue: 0.0, trigger: pass) { image, value in
                image.rotationEffect(.degrees(search ? value * -13 : 0), anchor: .bottomTrailing)
                    .offset(y: search ? 0 : -2 * value)
            } keyframes: { _ in
                CubicKeyframe(1, duration: 0.23)
                CubicKeyframe(search ? -0.5 : 0, duration: 0.24)
                CubicKeyframe(search ? 0.2 : 0, duration: 0.19)
                CubicKeyframe(0, duration: 0.19)
            }
            .onHover { inside in if inside && !reduced { pass += 1 } }
    }
}

// Measure against the compact width even when expanded, so wrapping can't oscillate.
private struct ComposerLayout: Layout {
    let expanded: Bool
    private func frames(_ width: CGFloat, _ views: Subviews) -> [CGRect] {
        let left = views[1].sizeThatFits(.unspecified)
        let right = views[2].sizeThatFits(.unspecified)
        let room = max(1, width - left.width - right.width - 16)
        let narrow = views[0].sizeThatFits(.init(width: room, height: nil))
        let wrap = expanded || narrow.height > 30 || room < 130
        let fieldWidth = wrap ? max(1, width - 16) : room
        let fieldHeight = wrap ? views[0].sizeThatFits(.init(width: fieldWidth, height: nil)).height : narrow.height
        let y = wrap ? max(48, fieldHeight + 24) : 0
        return [
            CGRect(x: wrap ? 8 : left.width + 8, y: wrap ? 8 : (38 - fieldHeight)/2, width: fieldWidth, height: fieldHeight),
            CGRect(origin: CGPoint(x: 0, y: y), size: left),
            CGRect(origin: CGPoint(x: width - right.width, y: y), size: right)
        ]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? 768, 768)
        return CGSize(width: width, height: frames(width, subviews).map(\.maxY).max() ?? 38)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, rect) in zip(subviews, frames(bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}

private struct MacReveal: ViewModifier {
    let pending: Bool
    let step: Int
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        let waiting = pending && !reduced
        content
            .opacity(waiting ? (step == 3 ? 0.65 : 0) : 1)
            .offset(y: waiting && step != 3 ? 5 : 0)
            .animation(reduced ? nil : .easeOut(duration: 0.22).delay(Double(step) * 0.08), value: waiting)
    }
}

struct ChatIconStyle: ButtonStyle {
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(configuration.isPressed ? 0.12 : hovered ? 0.075 : 0),
                        in: RoundedRectangle(cornerRadius: compact ? 9 : 18))
            .animation(reduced ? nil : .smooth(duration: 0.16), value: hovered)
            .animation(reduced ? nil : .smooth(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

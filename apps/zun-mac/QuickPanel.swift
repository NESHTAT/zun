import Carbon.HIToolbox
import SwiftUI

// Register just the shortcut, without an Accessibility grant or keyboard monitor.
@MainActor final class QuickShortcut: ObservableObject {
    static let shared = QuickShortcut()
    private let preference = "zunQuickShortcut"
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var invoke: (() -> Void)?
    @Published private(set) var enabled = false
    @Published private(set) var conflict = false

    func install(_ action: @escaping () -> Void) {
        invoke = action
        if UserDefaults.standard.bool(forKey: preference) { set(true) }
    }

    func set(_ requested: Bool) {
        conflict = false
        if requested && hotKey == nil {
            let target = GetApplicationEventTarget()
            if handler == nil {
                var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                let result = InstallEventHandler(target, { _, event, _ in
                    var key = EventHotKeyID()
                    guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject),
                            EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                          key.signature == 0x5A554E51, key.id == 1 else { return OSStatus(eventNotHandledErr) }
                    MainActor.assumeIsolated {
                        if QuickShortcut.shared.enabled { QuickShortcut.shared.invoke?() }
                    }
                    return noErr
                }, 1, &type, nil, &handler)
                guard result == noErr else { conflict = true; return }
            }
            let id = EventHotKeyID(signature: 0x5A554E51, id: 1)
            conflict = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), id, target, 0, &hotKey) != noErr
        } else if !requested {
            release()
        }
        enabled = hotKey != nil
        UserDefaults.standard.set(enabled, forKey: preference)
    }

    func release() {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
        enabled = false
    }
}

struct QuickPreference: View {
    @ObservedObject private var shortcut = QuickShortcut.shared
    var body: some View {
        Toggle(isOn: Binding(get: { shortcut.enabled }, set: shortcut.set)) {
            HStack {
                Text(text("Quick chat from any app", "Быстрый чат из любого приложения"))
                Spacer()
                Text(text("⌥Space", "⌥Пробел")).foregroundStyle(.secondary)
            }
        }
        if shortcut.conflict {
            Text(text("Shortcut unavailable. Check Keyboard Shortcuts in System Settings.",
                      "Сочетание недоступно. Проверьте сочетания клавиш в настройках macOS."))
                .foregroundStyle(.orange).font(.callout)
        }
    }
}

final class QuickPanel: NSPanel {
    static let compactHeight: CGFloat = 136
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        contentViewController = nil
    }
    override func resignKey() {
        super.resignKey()
        if isVisible { orderOut(nil) }
    }
}

enum QuickAction: CaseIterable {
    case translate, shorten, fix, explain
    var label: String {
        switch self {
        case .translate: text("Translate", "Перевести")
        case .shorten: text("Summarize", "Сократить")
        case .fix: text("Proofread", "Исправить")
        case .explain: text("Explain code", "Объяснить код")
        }
    }
    func prepare(_ draft: String) -> String {
        let task: String
        switch self {
        case .translate: task = text("Translate into English:", "Переведи на русский язык:")
        case .shorten: task = text("Summarize the key points:", "Кратко изложи главное:")
        case .fix: task = text("Correct spelling and grammar without changing meaning:", "Исправь ошибки, сохранив смысл:")
        case .explain: task = text("Explain this code:", "Объясни этот код:")
        }
        return task + "\n" + draft
    }
}

extension Runtime {
    func chatModelTitle(_ catalog: Catalog) -> String {
        if catalog.optimized { return "Qwen4 35B · A3B" }
        if catalog.serverMode { return catalog.serverTitle }
        if let name = status.model, child != nil && local == nil { return name }
        return catalog.localModel != nil
            ? persona?.name ?? catalog.localTitle : text("Choose model", "Выбрать модель")
    }
}

struct QuickChat: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    let expand: () -> Void
    let close: () -> Void
    let resize: (CGFloat) -> Void
    @FocusState private var focused: Bool
    @ViewState private var inputHeight: CGFloat = 34

    private var locked: Bool {
        runtime.asking || runtime.pendingQuestion != nil || runtime.dictating ||
            runtime.editing != nil || runtime.photo != nil
    }
    private var canSend: Bool {
        !locked && runtime.canSubmit(catalog) && !runtime.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var hasAnswer: Bool {
        runtime.asking || !runtime.interrupted.isEmpty || runtime.messages.last?.role == "assistant"
    }
    private var panelHeight: CGFloat {
        if hasAnswer { return 364 }
        return QuickPanel.compactHeight + max(0, inputHeight - 34) + (runtime.problem.isEmpty ? 0 : 66)
    }
    private func send() {
        guard canSend else { return }
        // Text pasted into Quick never opts into internet search.
        runtime.submitDraft(catalog, localOnly: true)
    }

    private var context: some View {
        HStack(spacing: 12) {
            let model = runtime.chatModelTitle(catalog)
            Text(verbatim: model).truncationMode(.middle).help(model)
            Spacer(minLength: 0)
            if runtime.pendingExcerpt != nil || runtime.photo != nil {
                let hint = text("Review attachments in chat", "Проверить вложения в чате")
                Button(action: expand) {
                    HStack(spacing: 8) {
                        if runtime.pendingExcerpt != nil {
                            Label(runtime.canvasID == nil ? text("Excerpt", "Отрывок") : "Canvas", systemImage: "paperclip")
                        }
                        if runtime.photo != nil {
                            Label(text("Photo", "Фото"), systemImage: "photo")
                        }
                    }.fixedSize().padding(.horizontal, 7).frame(height: 24).contentShape(Rectangle())
                }.buttonStyle(PanelButton()).help(hint).accessibilityHint(hint)
            }
            Text(text("Web search off", "Без веб-поиска")).fixedSize()
        }.font(.chat(12, weight: .medium)).lineLimit(1).foregroundStyle(PanelStyle.muted)
            .padding(.horizontal, 8).frame(height: 16)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            context
            HStack(spacing: 14) {
                PanelFox()
                TextField(runtime.pendingExcerpt == nil ? text("Ask ZUN or paste text", "Спросите ZUN или вставьте текст") :
                          text("Ask about the excerpt", "Вопрос об отрывке"), text: $runtime.composerQuestion, axis: .vertical)
                    .lineLimit(1...4).textFieldStyle(.plain).font(.chat(17)).focused($focused)
                    .help(text("Current chat · Web search off", "Текущий чат · Без веб-поиска"))
                    .disabled(locked).onSubmit(send)
                    .onKeyPress(.return, phases: .down) { key in
                        guard !key.modifiers.contains(.shift) else { return .ignored }
                        send()
                        return .handled
                    }
                Button { if runtime.asking { runtime.cancelAnswer() } else { send() } } label: {
                    Image(systemName: runtime.asking ? "stop.fill" : "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(runtime.asking || canSend ? Color.black : PanelStyle.muted)
                        .frame(width: 34, height: 34)
                        .background(runtime.asking || canSend ? Color.white : PanelStyle.raised, in: Circle())
                }.buttonStyle(.plain).disabled(!runtime.asking && !canSend)
                    .accessibilityLabel(runtime.asking ? text("Stop", "Остановить") : text("Send", "Отправить"))
            }.padding(.horizontal, 6).fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { area in
                    Color.clear.onChange(of: area.size.height, initial: true) { inputHeight = ceil(area.size.height) }
                }
            }
            HStack(spacing: 2) {
                if runtime.pendingQuestion != nil {
                    ProgressView(text("Loading model…", "Загрузка модели…")).controlSize(.small)
                } else if !runtime.asking && (locked || !runtime.canSubmit(catalog)) {
                    Button(action: expand) {
                        Text(text("Continue in the main chat", "Продолжить в основном чате")).padding(7)
                    }
                } else if !runtime.asking {
                    ForEach(QuickAction.allCases, id: \.self) { action in
                        Button {
                            guard !locked else { return }
                            runtime.composerQuestion = action.prepare(runtime.composerQuestion)
                            focused = true
                        } label: {
                            Text(action.label).lineLimit(1).padding(.horizontal, 8).frame(height: 30)
                        }
                    }
                }
                Spacer(minLength: 0)
                if !runtime.asking, runtime.interrupted.isEmpty, let last = runtime.messages.last, last.role == "assistant" {
                    CopyButton(value: last.content, title: text("Copy reply", "Скопировать ответ"))
                }
                Button(action: expand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 30, height: 30)
                }.help(text("Open full chat", "Открыть чат")).accessibilityLabel(text("Open full chat", "Открыть чат"))
                Button(action: close) { Image(systemName: "xmark").frame(width: 30, height: 30) }
                    .keyboardShortcut(.cancelAction).help(text("Hide", "Скрыть")).accessibilityLabel(text("Hide", "Скрыть"))
            }.buttonStyle(PanelButton())
            if !runtime.problem.isEmpty {
                Label(runtime.problem, systemImage: "exclamationmark.circle").lineLimit(3).textSelection(.enabled)
            }
            if hasAnswer {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if runtime.asking { LiveReplyView(reply: runtime.liveReply, compact: true) }
                        else if !runtime.interrupted.isEmpty { Text(runtime.interrupted) }
                        else if let last = runtime.messages.last {
                            Text(last.content)
                            if let note = last.info?.contextNote { Text(note).font(.caption).foregroundStyle(.secondary) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.defaultScrollAnchor(.bottom)
            }
        }.padding(.horizontal, 14).padding(.top, 16).padding(.bottom, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(PanelStyle.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.14)))
            .tint(.white).environment(\.colorScheme, .dark)
            .onAppear { focused = true }
            .onChange(of: panelHeight, initial: true) { resize(panelHeight) }
            .onChange(of: runtime.asking) { if !runtime.asking { focused = true } }
    }
}

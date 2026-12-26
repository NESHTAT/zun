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
        Toggle(text("Quick chat from any app · ⌥Space", "Быстрый чат из любого приложения · ⌥Пробел"),
               isOn: Binding(get: { shortcut.enabled }, set: shortcut.set))
        if shortcut.conflict {
            Text(text("Shortcut unavailable. Check Keyboard Shortcuts in System Settings.",
                      "Сочетание недоступно. Проверьте сочетания клавиш в настройках macOS."))
                .foregroundStyle(.orange).font(.callout)
        }
    }
}

final class QuickPanel: NSPanel {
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

struct QuickChat: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    let expand: () -> Void
    let close: () -> Void
    let resize: (Bool) -> Void
    @FocusState private var focused: Bool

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
    private var expanded: Bool {
        hasAnswer || !runtime.problem.isEmpty || runtime.draft.contains("\n") || runtime.draft.utf8.count > 46
    }
    private func send() {
        guard canSend else { return }
        // Text pasted into Quick never opts into internet search.
        runtime.submitDraft(catalog, localOnly: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZunFox(size: 28, mood: runtime.asking ? .working : .idle)
                Text("ZUN").font(.headline)
                Text(text("Current chat · Web search off", "Текущий чат · Без веб-поиска")).foregroundStyle(.secondary)
                Spacer()
                if !runtime.asking, runtime.interrupted.isEmpty, let last = runtime.messages.last, last.role == "assistant" {
                    CopyButton(value: last.content, title: text("Copy reply", "Скопировать ответ"))
                }
                Button(action: expand) { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .help(text("Open full chat", "Открыть чат"))
                Button(action: close) { Image(systemName: "xmark.circle.fill") }.keyboardShortcut(.cancelAction)
                    .help(text("Hide", "Скрыть"))
            }.buttonStyle(.plain)
            HStack(alignment: .bottom, spacing: 10) {
                TextField(text("Ask or paste text…", "Спросите или вставьте текст…"), text: $runtime.draft, axis: .vertical)
                    .lineLimit(1...4).textFieldStyle(.plain).font(.system(size: 18)).focused($focused)
                    .disabled(locked).onSubmit(send)
                    .onKeyPress(.return, phases: .down) { key in
                        guard !key.modifiers.contains(.shift) else { return .ignored }
                        send()
                        return .handled
                    }
                Button { if runtime.asking { runtime.cancelAnswer() } else { send() } } label: {
                    Image(systemName: runtime.asking ? "stop.fill" : "arrow.up")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 32, height: 32).background(Color.orange, in: Circle())
                }.buttonStyle(.plain).disabled(!runtime.asking && !canSend)
                    .accessibilityLabel(runtime.asking ? text("Stop", "Остановить") : text("Send", "Отправить"))
            }.padding(12).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
            if runtime.pendingQuestion != nil {
                ProgressView(text("Loading model…", "Загрузка модели…")).controlSize(.small)
            } else if !runtime.asking && (locked || !runtime.canSubmit(catalog)) {
                Button(text("Continue in the main chat", "Продолжить в основном чате"), action: expand)
            } else if !runtime.asking {
                HStack {
                    ForEach(QuickAction.allCases, id: \.self) { action in
                        Button(action.label) {
                            guard !locked else { return }
                            runtime.draft = action.prepare(runtime.draft)
                            focused = true
                        }
                    }
                }.controlSize(.small)
            }
            if !runtime.problem.isEmpty {
                Text(runtime.problem).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)
            }
            if hasAnswer {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if runtime.asking { LiveReplyView(reply: runtime.liveReply) }
                        else if !runtime.interrupted.isEmpty { Text(runtime.interrupted) }
                        else if let last = runtime.messages.last {
                            Text(last.content)
                            if let note = last.info?.contextNote { Text(note).font(.caption).foregroundStyle(.secondary) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.defaultScrollAnchor(.bottom)
            }
            Spacer(minLength: 0)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
            .onAppear { focused = true }
            .onChange(of: expanded, initial: true) { resize(expanded) }
            .onChange(of: runtime.asking) { if !runtime.asking { focused = true } }
    }
}

import SwiftUI

enum WorkspaceEngine: String, CaseIterable {
    case metal, omlx

    static let key = "workspaceQwenEngine"
    static let effortKey = "workspaceQwenEffort"
    static var preference: String { UserDefaults.standard.string(forKey: key) ?? "auto" }
    static func resolve(_ preference: String, loaded: Self?, metal: Bool, omlx: Bool) -> Self {
        if let manual = Self(rawValue: preference) { return manual }
        if let loaded, loaded == .metal ? metal : omlx { return loaded }
        return !metal && omlx ? .omlx : .metal
    }
    static let efforts = ["disabled", "low", "high", "xhigh"]
    static var effort: String {
        let value = UserDefaults.standard.string(forKey: effortKey) ?? ""
        return efforts.contains(value) ? value : "disabled"
    }
    func wireEffort(_ value: String) -> String {
        self == .omlx && value == "disabled" ? "off" : value
    }
    var modelID: String {
        switch self {
        case .metal: "Qwen4-35B-A3B-Uncensored-Mirai-M"
        case .omlx: "Qwen4-35B-A3B-Uncensored-MLX-oQ4e-MTP"
        }
    }
    var title: String { self == .metal ? "ZUN Metal" : "oMLX" }
    var accelerator: String { self == .metal ? "DFlash" : "MTP" }
    var detail: String { "\(title) · \(accelerator)" }
    var maxTokens: Int { self == .metal ? 1048576 : 262144 }
    var windows: [Int] { self == .metal ? [32,64,100,128,256,512,1024] : [32,64,100,128,256] }
    func windows(upTo limit: Int) -> [Int] {
        windows.filter { $0 * 1024 <= min(maxTokens, limit) }
    }
}

struct WorkspaceEngineMenu: View {
    let state: WorkspaceMenu.Snapshot
    let action: (String, [String:Any]) -> Void
    var expanded = false
    var showsModelRAM = true
    @AppStorage(WorkspaceEngine.key) private var preference = "auto"
    @AppStorage(WorkspaceEngine.effortKey) private var effort = "disabled"

    private var engine: WorkspaceEngine { state.engine(for: preference) }
    private var engines: some View {
        Picker(text("Engine", "Движок"), selection: $preference) {
            Text(expanded ? text("Auto", "Авто") : text("Auto · reuse loaded Qwen4", "Авто · использовать загруженную Qwen4")).tag("auto")
            ForEach(WorkspaceEngine.allCases, id: \.self) { item in
                Text(expanded ? item.title : item.detail).tag(item.rawValue).disabled(!state.supports(item))
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if state.supports(engine) {
            Picker(text("Reasoning", "Рассуждения"), selection: $effort) {
                Text(text("Off", "Выкл.")).tag("disabled")
                Text(text("Low", "Низкий")).tag("low")
                Text(text("High", "Высокий")).tag("high")
                Text(text("Extra high", "Предельный")).tag("xhigh")
            }
            Picker(text("Context", "Контекст"), selection: Binding(
                get: { state.context(for: engine) }, set: { action("window", ["window": $0]) }
            )) {
                ForEach(state.windows(for: engine), id: \.self) { k in
                    Text(k > 256 ? "\(k)K · beta" : "\(k)K").tag(k * 1024)
                }
            }
            if engine == .metal {
                Picker(text("Power mode", "Профиль"), selection: Binding(
                    get: { state.mode }, set: { if $0 != state.mode { action("mode", ["mode": $0]) } }
                )) {
                    ForEach(SmartSelect.Mode.allCases, id: \.self) { mode in
                        Text(mode.compactTitle).tag(mode.wireName)
                    }
                }.disabled(!state.canChangeProfile)
                if state.ready && state.loadedEngine == .metal {
                    Text(text("Changing the profile unloads the model.", "Смена профиля выгрузит модель."))
                        .font(.chat(12)).fixedSize(horizontal: false, vertical: true)
                } else if expanded && state.ready {
                    note(text("Unload the current model to change the Metal profile.",
                              "Чтобы сменить профиль Metal, выгрузите текущую модель."))
                }
            }
        } else {
            Text(WorkspaceEngine.allCases.contains(where: state.supports)
                 ? text("Engine unavailable. Choose Auto.", "Движок недоступен. Выберите «Авто».")
                 : text("No compatible Qwen4 engine.", "Нет совместимого движка Qwen4."))
        }
    }

    var body: some View {
        Group {
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    row(text("Loaded", "В памяти"), state.loadedEngine?.title ??
                        (state.ready ? text("Unknown", "Неизвестно") : text("None", "Нет")))
                    if showsModelRAM, state.ready, let ram = state.ram, ram.isFinite, ram >= 0 {
                        row(text("Model RAM", "Память модели"),
                            ram.formatted(.number.precision(.fractionLength(1))) + text(" GiB", " ГиБ"))
                    }
                    Divider()
                    if state.supports(engine) {
                        row(text("Next reply", "Следующий ответ"), engine.title)
                    }
                    engines
                    controls
                    if state.supports(engine) {
                        row(text("Accelerator", "Ускоритель"), engine.accelerator)
                        note(text("The accelerator may not be used for every reply.",
                                  "Ускоритель используется не для каждого ответа."))
                    }
                }.font(.chat(13)).pickerStyle(.menu).controlSize(.small)
            } else {
                compact
            }
        }.disabled(state.busy || (state.waiting ?? 0) > 0)
    }

    private func note(_ value: String) -> some View {
        Text(value).font(.chat(12)).foregroundStyle(.primary.opacity(0.72))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.primary.opacity(0.75))
            Spacer(minLength: 4)
            Text(value).fontWeight(.medium)
        }.accessibilityElement(children: .combine)
    }

    private var compact: some View {
        Menu {
            engines.pickerStyle(.inline)
            Divider()
            controls
            if state.ready, let active = state.loadedEngine {
                Divider()
                Text(text("Loaded: ", "В памяти: ") + active.title)
                if active != engine && state.supports(engine) { Text(text("Switch on next message", "Смена при следующем сообщении")) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: preference == "auto" ? "arrow.triangle.2.circlepath" : "cpu")
                Text(state.supports(engine) ? engine.title : text("Unavailable", "Недоступно")).lineLimit(1)
            }.font(.chat(12, weight: .medium)).padding(.horizontal, 10).frame(height: 36)
                .background(.primary.opacity(0.055), in: Capsule())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(text("Engine: ", "Движок: ") + engine.detail + ", " + state.status)
            .help(text("Engine, reasoning and context", "Движок, рассуждения и контекст"))
    }
}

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
    var detail: String { self == .metal ? "ZUN Metal · DFlash" : "oMLX · MTP" }
    var maxTokens: Int { self == .metal ? 1048576 : 262144 }
    var windows: [Int] { self == .metal ? [32,64,100,128,256,512,1024] : [32,64,100,128,256] }
    func windows(upTo limit: Int) -> [Int] {
        windows.filter { $0 * 1024 <= min(maxTokens, limit) }
    }
}

struct WorkspaceEngineMenu: View {
    let state: WorkspaceMenu.Snapshot
    let action: (String, [String:Any]) -> Void
    @AppStorage(WorkspaceEngine.key) private var preference = "auto"
    @AppStorage(WorkspaceEngine.effortKey) private var effort = "disabled"

    var body: some View {
        let engine = state.engine(for: preference)
        Menu {
            Picker(text("Engine", "Движок"), selection: $preference) {
                Text(text("Auto · reuse loaded Qwen4", "Авто · использовать загруженную Qwen4")).tag("auto")
                ForEach(WorkspaceEngine.allCases, id: \.self) { item in
                    Text(item.detail).tag(item.rawValue).disabled(!state.supports(item))
                }
            }.pickerStyle(.inline)
            Divider()
            Picker(text("Reasoning", "Рассуждения"), selection: $effort) {
                Text(text("Off", "Выкл.")).tag("disabled")
                Text(text("Low", "Низкий")).tag("low")
                Text(text("High", "Высокий")).tag("high")
                Text(text("Extra high", "Предельный")).tag("xhigh")
            }
            if state.supports(engine) {
                Picker(text("Context", "Контекст"), selection: Binding(
                    get: { state.context(for: engine) }, set: { action("window", ["window": $0]) }
                )) {
                    ForEach(state.windows(for: engine), id: \.self) { k in
                        Text(k > 256 ? "\(k)K · beta" : "\(k)K").tag(k * 1024)
                    }
                }
            } else {
                Text(text("Engine unavailable. Choose Auto.", "Движок недоступен. Выберите «Авто»."))
            }
            if engine == .metal && state.supports(engine) {
                Picker(text("Power mode", "Профиль"), selection: Binding(
                    get: { state.mode }, set: { action("mode", ["mode": $0]) }
                )) {
                    ForEach(SmartSelect.Mode.allCases, id: \.self) { mode in
                        Text(mode.compactTitle).tag(mode.wireName)
                    }
                }.disabled(state.ready && state.model != nil && state.model != engine.modelID)
            }
            if state.ready, let active = state.loadedEngine {
                Divider()
                Text(text("Loaded: ", "В памяти: ") + active.title)
                if active != engine && state.supports(engine) { Text(text("Switch on next message", "Смена при следующем сообщении")) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: preference == "auto" ? "arrow.triangle.2.circlepath" : "cpu")
                Text(engine.title).lineLimit(1)
            }.font(.chat(12, weight: .medium)).padding(.horizontal, 10).frame(height: 36)
                .background(.primary.opacity(0.055), in: Capsule())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(state.busy || (state.waiting ?? 0) > 0)
            .help(text("Engine, reasoning and context", "Движок, рассуждения и контекст"))
    }
}

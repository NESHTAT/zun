import SwiftUI
import UniformTypeIdentifiers

@main
struct Studio: App {
    var body: some Scene {
        WindowGroup {
            TabView {
                Reports().tabItem { Label("Ответы", systemImage: "text.bubble") }
                Planner().tabItem { Label("Память", systemImage: "memorychip") }
            }
            .tint(.orange)
        }
    }
}

private struct Page<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Image("Fox").renderingMode(.template).resizable().frame(width: 38, height: 38)
                    Text("zun\(Text(".").foregroundColor(.orange))")
                        .font(.system(.largeTitle, design: .serif))
                    Spacer()
                    Text("STUDIO").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Divider()
                Text(title).font(.system(.title, design: .serif, weight: .medium))
                content()
            }
            .padding(22).frame(maxWidth: 620)
        }
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.35))
    }
}

private struct Reports: View {
    private final class Document: ObservableObject {
        @Published var turns: [Turn] = []
        @Published var importing = false
        @Published var failed = false
    }

    @StateObject private var document = Document()

    var body: some View {
        Page(title: "Ответы с Mac") {
            if document.turns.isEmpty {
                Text("Сохраните вывод zun chat на Mac и передайте файл на iPhone через AirDrop.")
                Text("zun chat Inkling-2-Mini-Uncensored-ZUN_q4 \"Only one digit: 2+2?\" > reply.json")
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .padding().background(.background, in: RoundedRectangle(cornerRadius: 16))
            }
            ForEach(document.turns.indices, id: \.self) { i in
                let turn = document.turns[i]
                let t = turn.timing_ms
                VStack(alignment: .leading, spacing: 14) {
                    Text("ОТВЕТ 0\(i + 1)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(verbatim: turn.answer).font(.system(.title2, design: .serif)).textSelection(.enabled)
                    Divider()
                    LabeledContent("Вход / выход", value: "\(turn.prompt_tokens) / \(turn.generated_tokens)")
                    metric("Запрос", t.request)
                    metric("Охлаждение", t.cooldown)
                    metric("Библиотека Metal", t.library)
                    metric("До первого токена в ядре", t.engine_first_token)
                    metric("Остальные токены", t.remaining_tokens)
                    if let waits = turn.host_waits { LabeledContent("Ожиданий GPU", value: "\(waits)") }
                }.padding().background(.background, in: RoundedRectangle(cornerRadius: 18))
            }
            Button { document.importing = true } label: {
                Label("Открыть файл", systemImage: "folder").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(.black)
            if !document.turns.isEmpty {
                Button("Закрыть отчёт") { document.turns = [] }
            }
            Text("До четырёх ответов в формате JSON по строкам. Отчёт хранится только в памяти приложения.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .fileImporter(isPresented: $document.importing, allowedContentTypes: [.json, .plainText]) { result in
            do { document.turns = try Turn.load(result.get()) }
            catch { document.failed = true }
        }
        .alert("Не удалось прочитать отчёт", isPresented: $document.failed) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text("Выберите вывод zun chat с ответом и таймингами до 64 КиБ. Файл --check не содержит ответа.") }
    }

    private func metric(_ label: String, _ ms: Double) -> some View {
        LabeledContent(label, value: ms.formatted(.number.precision(.fractionLength(1))) + " мс")
            .monospacedDigit()
    }
}

private struct Planner: View {
    @AppStorage("macCapacityGiB") private var capacity = 36

    private func size(_ bytes: Int) -> String {
        (Double(bytes) / Double(MiniPlan.gib)).formatted(.number.precision(.fractionLength(2))) + " ГиБ"
    }

    var body: some View {
        Page(title: "Память Mac") {
            Text("INKLING MINI  ·  ZUN Q4  ·  4K").font(.caption.monospaced())
            Text(size(MiniPlan.total)).font(.system(.largeTitle, design: .serif))
            Picker("Память Mac", selection: $capacity) {
                ForEach([8, 16, 18, 24, 32, 36, 48, 64, 96, 128], id: \.self) { Text("\($0) ГиБ").tag($0) }
            }.pickerStyle(.menu)
            let delta = capacity * MiniPlan.gib - MiniPlan.total
            ProgressView(value: min(1, Double(MiniPlan.total) / Double(capacity * MiniPlan.gib)))
                .tint(delta < 0 ? .red : .orange)
            LabeledContent(delta < 0 ? "Не хватает" : "Расчётный остаток", value: size(abs(delta)))
            Divider()
            LabeledContent("Веса", value: size(MiniPlan.weights))
            LabeledContent("KV-кеш", value: size(MiniPlan.kv))
            LabeledContent("История свёрток", value: "\(MiniPlan.history / 1024) КиБ")
            LabeledContent("Резерв", value: size(MiniPlan.reserve))
            Text("Оценка для контекста 4096 на Mac. Реальная доступная память зависит от macOS и других приложений.")
                .font(.footnote).foregroundStyle(.secondary)
        }.monospacedDigit()
    }
}

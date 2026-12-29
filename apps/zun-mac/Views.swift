import SwiftUI
import CoreText

extension Font {
    private static let interAvailable: Bool = {
        guard let url = Bundle.main.url(forResource: "Inter", withExtension: "ttf", subdirectory: "Web") else { return false }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return NSFont(name: "Inter", size: 16) != nil
    }()

    static func chat(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        interAvailable ? .custom("Inter", fixedSize: size).weight(weight) : .system(size: size, weight: weight)
    }
}

// The native and browser chats share a single vector mascot.
struct RibbonFox: View {
    @Environment(\.colorScheme) private var scheme
    private static let onyx = Bundle.main.url(forResource: "onyx", withExtension: "svg", subdirectory: "Web")
        .flatMap { NSImage(contentsOf: $0) }
    var body: some View {
        Image(nsImage: scheme == .dark ? ribbonFox : (Self.onyx ?? ribbonFox))
            .renderingMode(.original).resizable().scaledToFit()
    }
}

// Animate only the artwork and heading, never the layout or the input controls.
struct ChatEntrance: ViewModifier, Animatable {
    enum Part { case fox, heading }
    @Environment(\.colorScheme) private var scheme
    let part: Part
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let fox = part == .fox
        let t = min(1, max(0, (progress - (fox ? 0 : 0.18)) / 0.68))
        let remaining = pow(1 - t, 3)
        content
            .overlay {
                if fox && progress > 0 && progress < 1 {
                    GeometryReader { area in
                        LinearGradient(colors: [.clear, .white.opacity(scheme == .dark ? 0.52 : 0.26), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: area.size.width * 0.55, height: area.size.height * 1.6)
                            .rotationEffect(.degrees(24))
                            .position(x: area.size.width * (2.2 * progress - 0.68), y: area.size.height / 2)
                    }
                    .mask { RibbonFox() }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .scaleEffect(fox ? 1 - 0.20 * remaining : 1)
            .offset(y: (fox ? 9 : 6) * remaining)
            .opacity(1 - (fox ? 0.76 : 1) * remaining)
    }
}

struct ZunFox: View {
    enum Mood { case idle, working, cooling, attention, ready }
    let size: CGFloat
    var mood: Mood = .idle
    var entrance: Double = 1
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var hovered = false

    private var tilt: Double {
        if reduced { return 0 }
        switch mood {
        case .working: return -7
        case .cooling: return 8
        case .attention: return -11
        case .ready: return -3
        case .idle: return hovered ? -5 : 0
        }
    }

    var body: some View {
        RibbonFox()
        .frame(width: size, height: size)
        .modifier(ChatEntrance(part: .fox, progress: entrance))
        .rotationEffect(.degrees(tilt))
        .animation(reduced ? nil : .easeInOut(duration: 0.18), value: tilt)
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .accessibilityHidden(true)
    }
}

private struct Brand: View {
    var body: some View {
        HStack(spacing: 7) {
            ZunFox(size: 30)
            Text("ZUN").font(.system(size: 19, weight: .semibold))
        }
    }
}

struct LibraryView: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    let windowVisible: Bool
    @ViewState private var previewRAM: Int64?
    private var locked: Bool { runtime.child != nil || catalog.busy || catalog.progress != nil }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                Brand().padding(.horizontal, 12)
                HStack {
                    Text(text("LOCAL MODELS", "ЛОКАЛЬНЫЕ МОДЕЛИ"))
                    Spacer()
                    Text("\(catalog.models.count + catalog.ggufs.count)")
                }.font(.caption.monospaced()).foregroundStyle(.secondary).padding(.horizontal, 12)
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(catalog.ggufs) { file in
                            Button { catalog.selectGGUF(file) } label: {
                                Label(file.title, systemImage: "doc")
                                    .lineLimit(3).multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(11)
                                    .background(.orange.opacity(catalog.gguf?.id == file.id ? 0.16 : 0),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        ForEach(catalog.models) { model in
                            Button {
                                catalog.select(model.name)
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: model.missing.isEmpty ? "cube" : "exclamationmark.triangle")
                                        .foregroundStyle(model.missing.isEmpty ? Color.secondary : .orange)
                                    Text(model.name).lineLimit(3).multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(11)
                                .background(.orange.opacity(catalog.gguf == nil && catalog.selection == model.name ? 0.16 : 0),
                                            in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                Divider()
                Button { catalog.chooseDirectory() } label: {
                    Label(text("Choose directory…", "Выбрать каталог…"), systemImage: "folder")
                }.buttonStyle(.plain).padding(.horizontal, 12)
            }
            .padding(14).frame(width: 256).background(.bar).disabled(locked)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("APPLE SILICON  /  \(catalog.capacity) " + text("GiB", "ГиБ"))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    Spacer()
                    Button { catalog.refresh() } label: {
                        Label(text("Refresh", "Обновить"), systemImage: "arrow.clockwise")
                    }.keyboardShortcut("r").disabled(locked)
                }.padding(.horizontal, 28).padding(.vertical, 16)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        Text(catalog.selection ?? text("Model library", "Библиотека моделей"))
                            .font(.system(size: 27, weight: .medium, design: .serif))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Report(catalog: catalog, runtime: runtime, compact: false, free: previewRAM)
                            .previewMemory(while: windowVisible && catalog.gguf != nil && !runtime.ready,
                                           into: $previewRAM)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(28)
                }
                Divider()
                HStack {
                    Label(text("Index only · no inference", "Только индекс · без генерации"), systemImage: "doc.text")
                    Spacer()
                    if let root = catalog.root {
                        Button(text("Show in Finder", "Показать в Finder")) {
                            let selected = catalog.gguf?.file ?? catalog.selection.map { root.appendingPathComponent($0) } ?? root
                            NSWorkspace.shared.activateFileViewerSelecting([selected])
                        }.buttonStyle(.link)
                    }
                }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 28).padding(.vertical, 14)
            }
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct Report: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    let compact: Bool
    let free: Int64?

    var body: some View {
        if catalog.busy {
            ProgressView(text("Checking files…", "Проверка файлов…")).controlSize(.small)
        } else if let message = catalog.message {
            Label(message, systemImage: "exclamationmark.triangle").textSelection(.enabled)
        } else if let file = catalog.gguf {
            Label("GGUF · llama.cpp · \(memory(file.size))", systemImage: "doc")
            if file.museGlimmer { Text("Muse Glimmer · 52 " + text("layers", "слоя")) }
            let (tokens, cache) = runtime.allocation(for: file, available: free)
            if runtime.ready {
                Text("\(tokens / 1024)K · RAM ≈ \(memory(file.budget(context: tokens) + cache.bytes))")
                    .foregroundStyle(.secondary)
            } else if let free {
                let plan = file.estimate(available: free, context: tokens, cache: cache)
                Text(plan.summary).foregroundStyle(plan.status == "BLOCKED" ? Color.orange : Color.secondary)
            }
        } else if let model = catalog.current, !model.missing.isEmpty {
            Label(text("Missing or unreadable files", "Нет файлов или они недоступны"),
                  systemImage: "exclamationmark.triangle")
            Text(model.missing.joined(separator: "\n")).font(.callout.monospaced()).textSelection(.enabled)
        } else if let inspection = catalog.inspection {
            HStack {
                Label(text("Index valid", "Индекс проверен"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
                Text(text("Tensors: ", "Тензоры: ") + inspection.weights.tensors.formatted())
            }.font(.callout)
            if let plan = inspection.estimate {
                MemoryPlan(plan: plan, budget: $catalog.budget, capacity: catalog.capacity, compact: compact)
            } else {
                LabeledContent(text("Weight file", "Файл весов"), value: memory(inspection.weights.fileBytes))
                Text(text("No memory plan for this layout.",
                          "Для этой архитектуры пока нет расчёта памяти.")).foregroundStyle(.secondary)
            }
        } else {
            Text(text("Choose a directory with model folders.", "Выберите каталог с папками моделей."))
        }
    }
}

private struct MemoryPlan: View {
    let plan: Estimate
    @Binding var budget: Double
    let capacity: Int
    let compact: Bool

    private var margin: Int64 { Int64(budget) * gib - plan.totalBytes }

    private func item(_ label: String, _ bytes: Int64, _ color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label)
            Spacer()
            Text(memory(bytes))
        }.font(.callout)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            Text(text("ESTIMATE  /  ", "РАСЧЁТ  /  ") + "\(plan.context)" + text(" TOKENS", " ТОКЕНОВ"))
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(memory(plan.totalBytes)).font(.system(size: compact ? 25 : 35, weight: .medium))
            if let hybrid = plan.qwen4 {
                Text("Qwen4 · \(hybrid.deltaLayers) DeltaNet · \(hybrid.sparseLayers.count) Sparse Attention")
                    .font(.callout)
                Text(text("Text memory estimate only. No built-in Qwen4 generation yet.",
                          "Оценка для текста. Встроенное ядро пока не генерирует ответы Qwen4."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                let factor = geo.size.width / CGFloat(plan.totalBytes)
                HStack(spacing: 0) {
                    Color.primary.frame(width: CGFloat(plan.weightsBytes) * factor)
                    Color.orange.frame(width: CGFloat(plan.kvBytes + plan.historyBytes) * factor)
                    Color.secondary.opacity(0.55)
                }
            }.frame(height: 10).clipShape(Capsule())
            item(text("Weights", "Веса"), plan.weightsBytes, .primary)
            item(plan.qwen4 == nil ? text("KV + history", "KV + история") : text("KV + state + index", "KV + состояние + индекс"),
                 plan.kvBytes + plan.historyBytes, .orange)
            item(text("Reserve", "Резерв"), plan.reserveBytes, .secondary)
            Divider()
            LabeledContent(text("Model budget", "Бюджет модели"), value: memory(Int64(budget) * gib))
            Slider(value: $budget, in: 1...Double(capacity), step: 1)
                .tint(.orange)
                .accessibilityLabel(text("Model budget in GiB", "Бюджет модели в ГиБ"))
            Text((margin < 0 ? text("Short by ", "Не хватает ") : text("Remaining: ", "Останется ")) + memory(abs(margin)))
                .foregroundStyle(margin < 0 ? Color.orange : .primary).fontWeight(.medium)
            if !compact {
                Text(text("Set the budget after accounting for macOS and apps. This is not a live memory reading.",
                          "Задайте бюджет за вычетом macOS и приложений. Это не замер свободной памяти."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit().padding(compact ? 0 : 20)
        .background(.secondary.opacity(compact ? 0 : 0.065), in: RoundedRectangle(cornerRadius: 12))
    }
}

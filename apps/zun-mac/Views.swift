import SwiftUI

private struct Brand: View {
    var body: some View {
        HStack(spacing: 7) {
            Image(nsImage: fox).resizable().frame(width: 30, height: 30)
            (Text("zun") + Text(".").foregroundColor(.orange))
                .font(.system(size: 30, weight: .medium, design: .serif))
            Text("STUDIO").font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }
}

struct StudioWindow: View {
    @ObservedObject var catalog: Catalog

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                Brand().padding(.horizontal, 12)
                HStack {
                    Text(text("MODEL FOLDERS", "ПАПКИ МОДЕЛЕЙ"))
                    Spacer()
                    Text("\(catalog.models.count)")
                }.font(.caption.monospaced()).foregroundStyle(.secondary).padding(.horizontal, 12)
                ScrollView {
                    LazyVStack(spacing: 4) {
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
                                .background(.orange.opacity(catalog.selection == model.name ? 0.16 : 0),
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
            .padding(14).frame(width: 256).background(.bar)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("APPLE SILICON  /  \(catalog.capacity) " + text("GiB", "ГиБ"))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    Spacer()
                    Button { catalog.refresh() } label: {
                        Label(text("Refresh", "Обновить"), systemImage: "arrow.clockwise")
                    }.keyboardShortcut("r").disabled(catalog.busy)
                }.padding(.horizontal, 28).padding(.vertical, 16)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        Text(catalog.selection ?? text("Model library", "Библиотека моделей"))
                            .font(.system(size: 27, weight: .medium, design: .serif))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Report(catalog: catalog, compact: false)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(28)
                }
                Divider()
                HStack {
                    Label(text("Index only · no inference", "Только индекс · без генерации"), systemImage: "doc.text")
                    Spacer()
                    if let root = catalog.root {
                        Button(text("Show in Finder", "Показать в Finder")) {
                            let folder = catalog.selection.map { root.appendingPathComponent($0) } ?? root
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }.buttonStyle(.link)
                    }
                }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 28).padding(.vertical, 14)
            }
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct Report: View {
    @ObservedObject var catalog: Catalog
    let compact: Bool

    var body: some View {
        if catalog.busy {
            ProgressView(text("Checking files…", "Проверка файлов…")).controlSize(.small)
        } else if let message = catalog.message {
            Label(message, systemImage: "exclamationmark.triangle").textSelection(.enabled)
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
                Text(text("Memory planning is available for Inkling 4K only.",
                          "Расчёт памяти доступен только для Inkling 4K.")).foregroundStyle(.secondary)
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
            GeometryReader { geo in
                let factor = geo.size.width / CGFloat(plan.totalBytes)
                HStack(spacing: 0) {
                    Color.primary.frame(width: CGFloat(plan.weightsBytes) * factor)
                    Color.orange.frame(width: CGFloat(plan.kvBytes + plan.historyBytes) * factor)
                    Color.secondary.opacity(0.55)
                }
            }.frame(height: 10).clipShape(Capsule())
            item(text("Weights", "Веса"), plan.weightsBytes, .primary)
            item(text("KV + history", "KV + история"), plan.kvBytes + plan.historyBytes, .orange)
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

struct Panel: View {
    @ObservedObject var catalog: Catalog
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Brand()
                Spacer()
                Button { catalog.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(catalog.busy).help(text("Refresh", "Обновить"))
            }
            if let current = catalog.selection {
                Menu {
                    ForEach(catalog.models) { entry in
                        Button { catalog.select(entry.name) } label: {
                            if entry.name == current { Label(entry.name, systemImage: "checkmark") }
                            else { Text(entry.name) }
                        }
                    }
                } label: {
                    Text(current).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity)
                }
            }
            Report(catalog: catalog, compact: true)
            Divider()
            HStack {
                Button(text("Open Studio", "Открыть Studio")) {
                    openWindow(id: "studio")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button(text("Quit", "Выйти")) { NSApp.terminate(nil) }
            }
        }.padding(18).frame(width: 350).background(Color(nsColor: .windowBackgroundColor))
    }
}

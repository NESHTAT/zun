import SwiftUI

struct LauncherModel: Identifiable {
    let id: String
    let name: String
    let engine: String
    let symbol: String
    let selected: Bool
    var required: Int64? = nil
    let select: () -> Void

    func matches(_ query: String) -> Bool {
        let label = name + " " + engine
        return query.split(whereSeparator: \.isWhitespace).allSatisfy {
            label.localizedStandardContains(String($0))
        }
    }
}

struct ModelLauncher<Actions: View>: View {
    let models: [LauncherModel]
    let available: Int64?
    let locked: Bool
    var sessionActive = false
    let close: () -> Void
    let find: () -> Void
    @ViewBuilder let actions: () -> Actions
    @ViewState private var query = ""
    @ViewState private var hover: String?
    @FocusState private var searching: Bool

    private func choose(_ model: LauncherModel) {
        guard !locked else { return }
        close()
        if !model.selected { model.select() }
    }

    var body: some View {
        let results = models.filter { $0.matches(query) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(text("Search models or engines", "Поиск модели или движка"), text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onSubmit { if results.count == 1, let match = results.first { choose(match) } }
                if !query.isEmpty {
                    Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(text("Clear", "Очистить"))
                }
            }.padding(10).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(text("On this Mac", "На этом Mac") + " · \(results.count)")
                Spacer()
                if let available { Text(text("Available: ", "Доступно: ") + memory(available)) }
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 5)
            if results.isEmpty {
                Text(text("No matching local models", "Подходящих локальных моделей нет"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 55)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results) { model in
                            Button { choose(model) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: model.symbol).foregroundStyle(.orange)
                                        .frame(width: 32, height: 32)
                                        .background(.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(model.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                                        HStack(spacing: 5) {
                                            Text(model.engine)
                                            if let required = model.required {
                                                Text("· RAM ≈ " + memory(required))
                                                if !sessionActive, let available, available < required {
                                                    let missing = required - available
                                                    Text("−" + (missing < gib
                                                        ? "\((missing + (1 << 20) - 1) >> 20)" + text(" MiB", " МиБ")
                                                        : memory(missing))).foregroundStyle(.orange)
                                                }
                                            }
                                        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                    if model.selected { Image(systemName: "checkmark").foregroundStyle(.orange) }
                                }.padding(.horizontal, 8).frame(height: 52)
                                    .background(.primary.opacity(hover == model.id ? 0.09 : model.selected ? 0.05 : 0),
                                                in: RoundedRectangle(cornerRadius: 10))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(locked).help(model.name)
                                .accessibilityAddTraits(model.selected ? .isSelected : [])
                                .onHover { inside in hover = inside ? model.id : nil }
                        }
                    }
                }.frame(height: CGFloat(min(4, results.count) * 54))
            }
            if sessionActive {
                Text(text("Session active. Memory estimates are for a fresh launch.",
                          "Сессия активна. Оценки памяти указаны для нового запуска."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if locked {
                Text(text("Finish the current operation and unload the model to switch.",
                          "Для смены модели завершите операцию и выгрузите модель."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button { close(); find() } label: {
                    Label(text("Find a model", "Найти модель"), systemImage: "plus.circle")
                }.buttonStyle(.plain).foregroundStyle(.orange)
                Spacer()
                actions()
            }.padding(.horizontal, 5).frame(height: 24)
        }.padding(12).frame(width: 392)
            .onAppear { searching = true }
            .onExitCommand(perform: close)
    }
}

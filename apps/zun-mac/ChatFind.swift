import SwiftUI

struct ChatFind: View {
    struct Hit: Sendable {
        let id: UUID
        let preview: String
    }

    nonisolated static func matches(_ messages: [Message], query: String) -> [Hit] {
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return [] }
        var hits: [Hit] = []
        for message in messages {
            if Task.isCancelled { return [] }
            let body = message.content
            guard message.role == "user" || message.role == "assistant",
                  let range = body.localizedStandardRange(of: phrase) else { continue }
            let start = body.index(range.lowerBound, offsetBy: -24, limitedBy: body.startIndex) ?? body.startIndex
            let sample = body[start...].prefix(112)
            let line = sample.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            hits.append(Hit(id: message.id, preview: (start == body.startIndex ? "" : "…") + line))
        }
        return hits
    }

    let messages: [Message]
    @Binding var selected: UUID?
    let close: () -> Void
    @ViewState private var query = ""
    @ViewState private var hits: [Hit] = []
    @ViewState private var index = 0
    @ViewState private var completed = ""
    @FocusState private var focused: Bool

    private func move(_ step: Int) {
        guard completed == query, !hits.isEmpty else { return }
        index = (index + step + hits.count) % hits.count
        selected = hits[index].id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(text("Find in chat", "Найти в чате"), text: $query)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { move(1) }.onExitCommand(perform: close)
                if completed == query && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(hits.isEmpty ? text("No matches", "Не найдено") : "\(index + 1) / \(hits.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Group {
                    Button { move(-1) } label: { Image(systemName: "chevron.up") }
                        .help(text("Previous message", "Предыдущее сообщение"))
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                    Button { move(1) } label: { Image(systemName: "chevron.down") }
                        .help(text("Next message", "Следующее сообщение"))
                        .keyboardShortcut("g", modifiers: .command)
                }.disabled(hits.count < 2 || completed != query)
                Button(action: close) { Image(systemName: "xmark") }
                    .help(text("Close search", "Закрыть поиск"))
            }.buttonStyle(.plain)
            if completed == query && hits.indices.contains(index) {
                Text(verbatim: hits[index].preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(10).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 22).padding(.bottom, 6)
        .onAppear { focused = true }
        .task(id: query) {
            let value = query
            selected = nil
            hits = []
            index = 0
            completed = ""
            guard !value.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            let job = Task.detached(priority: .userInitiated) { [messages] in Self.matches(messages, query: value) }
            let result = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, query == value else { return }
            hits = result
            completed = value
            selected = result.first?.id
        }
    }
}

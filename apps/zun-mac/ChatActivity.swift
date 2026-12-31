import SwiftUI

// Transient state only. Completed turns use AnswerInfo from the selected transcript.
struct TurnActivity {
    enum Phase {
        case idle, searching, context, checking, waiting, streaming, stopped, failed

        var ended: Bool { self == .stopped || self == .failed }

        var title: String {
            switch self {
            case .idle: text("No active request", "Нет активного запроса")
            case .searching: text("Searching the web", "Поиск в интернете")
            case .context: text("Preparing context", "Подготовка контекста")
            case .checking: text("Checking launch conditions", "Проверка условий запуска")
            case .waiting: text("Waiting for text", "Ожидание текста")
            case .streaming: text("Receiving text", "Получение текста")
            case .stopped: text("Request stopped", "Запрос остановлен")
            case .failed: text("Request failed", "Ошибка запроса")
            }
        }
    }

    var phase: Phase = .idle
    var sources: [LookupSource] = []

    mutating func cancel(failed: Bool = false) {
        if phase != .failed { phase = failed ? .failed : .stopped }
        sources = []
    }
}

private struct ReplyReasoning: View {
    let content: String
    let active: Bool
    @ViewState private var expanded = false

    var body: some View {
        ReasoningView(content: content, active: active, expanded: $expanded)
    }
}

// Keep display-link updates local to the live status, outside the transcript picker.
private struct LiveActivity: View {
    @ObservedObject var reply: LiveReply
    let phase: TurnActivity.Phase

    private var symbol: String {
        switch phase {
        case .searching: "globe"
        case .context: "doc.text"
        case .checking: "cpu"
        case .streaming: "text.alignleft"
        default: "clock"
        }
    }

    var body: some View {
        let thinking = !reply.reasoning.isEmpty && reply.frame.characters.isEmpty
        if !thinking {
            Label(phase.title, systemImage: symbol).font(.callout)
        }
        if !reply.reasoning.isEmpty {
            ReplyReasoning(content: reply.reasoning, active: thinking).id(reply.messageID)
        }
    }
}

struct ChatActivity: View {
    @ObservedObject var runtime: Runtime
    let archive: ChatRecord?
    @ViewState private var selected: UUID?

    private var transcript: [Message] { archive?.messages ?? runtime.messages }

    private func step(_ symbol: String, _ label: String, active: Bool = false) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 22, height: 22)
                .foregroundStyle(active ? Color.orange : .secondary)
            Text(label).font(.callout)
            Spacer(minLength: 0)
        }.accessibilityElement(children: .combine)
    }

    private func completed(_ answer: Message) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let info = answer.info
            let links = info?.sources?.filter { $0.url != nil } ?? []
            if info?.image == true { step("photo", text("Image attached", "Было фото")) }
            if let note = info?.contextNote {
                Label(note, systemImage: "text.badge.minus").font(.caption).foregroundStyle(.secondary)
            }
            step("checkmark.circle", text("Reply received", "Ответ получен"))
            if !answer.reasoning.isEmpty {
                ReplyReasoning(content: answer.reasoning, active: false).id(answer.id)
            }
            if let info, !info.rows.isEmpty {
                AnswerMetrics(info: info)
            } else {
                Text(text("No measurements saved for this reply.", "Для этого ответа нет сохранённых замеров."))
                    .font(.chat(12)).foregroundStyle(.primary.opacity(0.75))
            }
            if !links.isEmpty { SourceCards(sources: links).id(answer.id) }
        }
    }

    var body: some View {
        let replies = transcript.indices.filter { transcript[$0].role == "assistant" }
        let live = archive == nil && (runtime.asking || runtime.pendingQuestion != nil)
        let stopped = archive == nil && !live && runtime.turnActivity.phase.ended
        let chosen = replies.first { transcript[$0].id == selected } ?? replies.last
        VStack(alignment: .leading, spacing: 12) {
            if live {
                Text(text("Current request", "Текущий запрос")).font(.headline)
                if runtime.pendingQuestion != nil {
                    step("cpu", runtime.label, active: true)
                } else {
                    let activity = runtime.turnActivity
                    LiveActivity(reply: runtime.liveReply, phase: activity.phase)
                    if !activity.sources.isEmpty { SourceCards(sources: activity.sources) }
                }
            } else {
                if stopped {
                    step(runtime.turnActivity.phase == .failed ? "exclamationmark.triangle" : "stop.circle",
                         runtime.turnActivity.phase.title, active: true)
                    if !replies.isEmpty { Divider() }
                }
                if let chosen {
                    let answer = transcript[chosen]
                    if replies.count > 1 {
                        HStack {
                            Text(archive == nil ? text("Chat", "Чат") : text("Archive", "Архив")).font(.headline)
                            Spacer()
                            Picker(text("Reply", "Ответ"), selection: Binding(
                                get: { answer.id }, set: { selected = $0 }
                            )) {
                                ForEach(Array(replies.enumerated()), id: \.element) { n, index in
                                    Text(text("Reply ", "Ответ ") + "\(n + 1)").tag(transcript[index].id)
                                }
                            }.labelsHidden().fixedSize()
                        }
                    } else if archive != nil || stopped {
                        Text(archive != nil ? text("Archive", "Архив") : text("Previous reply", "Предыдущий ответ"))
                            .font(.headline)
                    }
                    if chosen > 0, transcript[chosen - 1].role == "user" {
                        Text(verbatim: String(transcript[chosen - 1].content.prefix(180)))
                            .lineLimit(3).foregroundStyle(.primary.opacity(0.75)).font(.callout)
                    }
                    completed(answer)
                } else if !stopped {
                    Text(text("Request steps and reply statistics will appear here.",
                              "Здесь появятся этапы запроса и статистика ответа."))
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
        }
        .onChange(of: archive?.id) { selected = nil }
        .onChange(of: transcript.last?.id) { selected = nil }
        .onChange(of: live) { selected = nil }
    }
}

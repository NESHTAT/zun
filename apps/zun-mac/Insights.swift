import SwiftUI

// Keep counters only. A missing measurement must not count as a zero.
struct ReplyCounters: Codable {
    var replies = 0
    var measured = 0
    var input = 0
    var output = 0
    var cacheInput = 0
    var reused = 0
    var firstSamples = 0
    var firstSeconds = 0.0
    var firstMean: Double? { firstSamples > 0 ? firstSeconds / Double(firstSamples) : nil }
    var reuse: Double? { cacheInput > 0 ? Double(reused) / Double(cacheInput) : nil }

    mutating func record(_ answer: AnswerInfo) {
        replies += 1
        if let first = answer.first, first.isFinite, first >= 0 {
            firstSamples += 1
            firstSeconds += first
        }
        guard let prompt = answer.input, let generated = answer.output, prompt >= 0, generated >= 0 else { return }
        measured += 1
        input += prompt
        output += generated
        if let cached = answer.cached, (0...prompt).contains(cached) {
            cacheInput += prompt
            reused += cached
        }
    }
}

@MainActor final class LocalInsights: ObservableObject {
    private let defaults: UserDefaults
    private let storage = "ZUN.dailyReplyCounters"
    private let preference = "ZUN.keepDailyReplyCounters"
    @Published private(set) var enabled: Bool
    @Published private(set) var days: [String: ReplyCounters] = [:]
    @Published private(set) var current = ReplyCounters()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: preference)
        if enabled, let data = defaults.data(forKey: storage),
           let decoded = try? JSONDecoder().decode([String: ReplyCounters].self, from: data) {
            days = decoded
            prune(at: Date())
        }
    }

    private static func key(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    func week(at now: Date) -> [(date: Date, counts: ReplyCounters)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        return (-6...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            return (date, days[Self.key(date)] ?? ReplyCounters())
        }
    }

    private func prune(at now: Date) {
        let keys = Set(week(at: now).map { Self.key($0.date) })
        days = days.filter { keys.contains($0.key) }
        defaults.set(try? JSONEncoder().encode(days), forKey: storage)
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: preference)
        if !value { days = [:]; defaults.removeObject(forKey: storage) }
    }

    func record(_ info: AnswerInfo, at now: Date = Date()) {
        current.record(info)
        guard enabled else { return }
        days[Self.key(now), default: ReplyCounters()].record(info)
        prune(at: now)
    }
}

struct InsightsView: View {
    @ObservedObject var insights: LocalInsights
    @ViewState private var selectedDay: Date?

    var body: some View {
        let week = insights.week(at: Date())
        let selected = week.first { $0.date == selectedDay }
        let stats = selected?.counts ?? insights.current
        VStack(alignment: .leading, spacing: 16) {
            Toggle(text("Keep seven days of activity on this Mac", "Хранить статистику за 7 дней на этом Mac"),
                   isOn: Binding(get: { insights.enabled }, set: { value in
                       insights.setEnabled(value)
                       selectedDay = nil
                   })).toggleStyle(.switch)
            Text(text("Daily counters only, starting when enabled. Turning this off deletes the daily history.",
                      "Только дневные счётчики с момента включения. При выключении дневная история удаляется."))
                .font(.callout).foregroundStyle(.secondary)
            if insights.enabled {
                let maximum = max(1, week.map(\.counts.replies).max() ?? 1)
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(week, id: \.date) { day in
                        let active = selectedDay == day.date
                        Button {
                            selectedDay = active ? nil : day.date
                        } label: {
                            VStack(spacing: 7) {
                                Text(day.counts.replies.formatted()).font(.caption.monospacedDigit())
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(day.counts.replies == 0 ? Color.secondary.opacity(0.25) :
                                            Color.orange.opacity(active ? 1 : 0.65))
                                    .frame(width: 26, height: max(3, 74 * CGFloat(day.counts.replies) / CGFloat(maximum)))
                                Text(day.date, format: .dateTime.weekday(.abbreviated).day()).font(.caption)
                            }.frame(maxWidth: .infinity).padding(.vertical, 8)
                                .background(.primary.opacity(active ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain)
                         .accessibilityLabel(day.date.formatted(date: .long, time: .omitted))
                         .accessibilityValue(text("Replies: ", "Ответов: ") + "\(day.counts.replies)")
                    }
                }
            }
        }.tile()
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(selected?.date.formatted(date: .long, time: .omitted) ?? text("Since opening ZUN", "С запуска ZUN"))
                    .font(.headline)
                Spacer()
                if selected != nil {
                    Button(text("Since opening ZUN", "С запуска ZUN")) { selectedDay = nil }.buttonStyle(.link)
                }
            }
            LabeledContent(text("Completed replies", "Завершённые ответы"), value: stats.replies.formatted())
            LabeledContent(text("Input / output tokens", "Вход / выход, токены"),
                           value: stats.measured == 0 ? "—" : "\(stats.input.formatted()) / \(stats.output.formatted())")
            LabeledContent(text("Mean time to first text", "В среднем до первого текста"),
                           value: stats.firstMean.map { $0.formatted(.number.precision(.fractionLength(2))) + text(" s", " с") } ?? "—")
            LabeledContent(text("Input tokens reused", "Доля входных токенов из кеша"),
                           value: stats.reuse.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "—")
            if let reuse = stats.reuse { ProgressView(value: reuse).tint(.orange) }
            Text(text("ZUN chat only. Token counts: \(stats.measured) of \(stats.replies) replies. Cache share uses only reported samples.",
                      "Только чат ZUN. Токены измерены для \(stats.measured) из \(stats.replies) ответов. Доля кеша учитывает только известные значения."))
                .font(.caption).foregroundStyle(.secondary)
        }.monospacedDigit().tile()
    }
}

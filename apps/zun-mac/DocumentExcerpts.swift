import PDFKit
import SwiftUI

struct DocumentExcerpts: Sendable {
    static let draftLimit = 8192
    struct Passage: Identifiable, Sendable {
        let id: Int
        let page: Int
        let body: String
        var source: String { "PDF · " + text("page ", "стр. ") + "\(page)" }
        var excerpt: String { "[\(source)]\n" + body }
    }
    let passages: [Passage]
    let pageCount: Int

    static func read(_ url: URL) throws -> Self {
        try ChatStorage.validateAttachment(url, extensions: ["pdf"])
        let data = try ChatStorage.readFile(url, limit: 32 << 20)
        guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.allowsCopying,
              (1...500).contains(pdf.pageCount) else { throw CocoaError(.fileReadUnsupportedScheme) }
        var passages: [Passage] = []
        var total = 0
        for index in 0..<pdf.pageCount {
            try Task.checkCancellation()
            let content = autoreleasepool { pdf.page(at: index)?.string ?? "" }
            total += content.utf8.count
            guard total <= 4 << 20 else { throw CocoaError(.fileReadTooLarge) }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            var remaining = trimmed[...]
            while !remaining.isEmpty {
                let part = remaining.prefix(1200)
                let end = part.endIndex == remaining.endIndex ? part.endIndex :
                    (part.suffix(300).lastIndex(where: \.isWhitespace) ?? part.endIndex)
                let body = remaining[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    passages.append(Passage(id: passages.count, page: index + 1, body: body))
                }
                remaining = remaining[end...].drop(while: \.isWhitespace)
            }
        }
        guard !passages.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return Self(passages: passages, pageCount: pdf.pageCount)
    }

    func matching(_ query: String) -> [Passage] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? passages : passages.filter { $0.body.localizedStandardContains(value) }
    }
}

struct DocumentReview: View {
    let file: URL
    @ObservedObject var runtime: Runtime
    @Environment(\.dismiss) private var dismiss
    @ViewState private var document: DocumentExcerpts?
    @ViewState private var failed = false
    @ViewState private var query = ""
    @ViewState private var matches: [DocumentExcerpts.Passage] = []
    @ViewState private var excerpt = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(file.lastPathComponent, systemImage: "doc.text").font(.headline)
                .lineLimit(1).truncationMode(.middle)
            if let document {
                TextField(text("Find text on any page", "Найти текст на страницах"), text: $query)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text(text("Pages: ", "Страниц: ") + "\(document.pageCount)")
                    Spacer()
                    Text(text("Passages: ", "Фрагментов: ") + "\(matches.count)")
                }.font(.caption).foregroundStyle(.secondary)
                List(matches) { passage in
                    Button {
                        excerpt += (excerpt.isEmpty ? "" : "\n\n") + passage.excerpt
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(passage.source, systemImage: "plus.circle").foregroundStyle(.orange)
                            Text(passage.body).lineLimit(3).multilineTextAlignment(.leading)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.listStyle(.bordered)
                Text(text("Review the selected text. Only this excerpt goes into the draft.",
                          "Проверьте выбранный текст. В черновик попадёт только этот фрагмент.")).font(.callout)
                TextEditor(text: $excerpt).font(.body.monospaced()).frame(height: 124)
            } else if failed {
                Text(text("Choose an unlocked PDF with selectable text and copying allowed (≤32 MiB, 500 pages, 4 MiB of text).",
                          "Нужен открытый PDF с выделяемым текстом и разрешённым копированием: до 32 МиБ, 500 страниц и 4 МиБ текста."))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ProgressView(text("Reading on this Mac…", "Читаю на этом Mac…"))
                Spacer()
            }
            HStack {
                Button(text("Cancel", "Отменить")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                let bytes = excerpt.utf8.count
                Text("\(bytes) / \(DocumentExcerpts.draftLimit) B").font(.caption.monospacedDigit())
                    .foregroundStyle(bytes > DocumentExcerpts.draftLimit ? Color.orange : .secondary)
                Button(text("Insert in draft", "Вставить в черновик")) {
                    if runtime.insertExcerpt(excerpt) { dismiss() }
                }.buttonStyle(.borderedProminent)
                    .disabled(bytes > DocumentExcerpts.draftLimit || excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              runtime.asking || runtime.pendingQuestion != nil)
            }
        }.padding(20).frame(width: 560, height: 480)
            .task {
                let read = Task.detached(priority: .userInitiated) { try DocumentExcerpts.read(file) }
                do {
                    let result = try await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
                    guard !Task.isCancelled else { return }
                    document = result
                    matches = result.passages
                } catch { if !Task.isCancelled { failed = true } }
            }
            .task(id: query) {
                guard let document else { return }
                let value = query
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                let found = await Task.detached(priority: .userInitiated) { document.matching(value) }.value
                if !Task.isCancelled { matches = found }
            }
    }
}

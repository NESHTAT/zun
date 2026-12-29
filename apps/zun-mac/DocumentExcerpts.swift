import PDFKit
import SwiftUI

struct DocumentExcerpts: Sendable {
    static let draftLimit = 8192
    static func limitHint(_ available: Int) -> String {
        if available == 0 {
            return text("Remove the current excerpt to add another.", "Уберите текущий отрывок, чтобы добавить новый.")
        }
        return text("Shorten the excerpt to \(available) bytes.", "Сократите отрывок до \(available) байт.")
    }
    static let fileLimit = 8
    struct Passage: Identifiable, Sendable {
        let id: Int
        let fileIndex: Int
        let page: Int?
        let part: Int
        let body: String
        var source: String {
            if let page { return "PDF #\(fileIndex + 1) · " + text("page ", "стр. ") + "\(page)" }
            return text("File", "Файл") + " #\(fileIndex + 1) · " + text("part ", "фрагмент ") + "\(part)"
        }
        var excerpt: String { "[\(source)]\n" + body }
        func preview(_ query: String) -> String {
            guard !query.isEmpty, let match = body.localizedStandardRange(of: query) else { return body }
            let start = body.index(match.lowerBound, offsetBy: -42, limitedBy: body.startIndex) ?? body.startIndex
            return start == body.startIndex ? body : "…" + body[start...]
        }
    }
    let passages: [Passage]
    let pageCount: Int

    static func project(_ notes: [LocalProject.Note]) throws -> Self {
        var passages: [Passage] = []
        for (index, note) in notes.enumerated() {
            try split(note.content, file: index, page: nil, into: &passages)
        }
        return Self(passages: passages, pageCount: 0)
    }

    private static func split(_ content: String, file: Int, page: Int?, into passages: inout [Passage]) throws {
        try Task.checkCancellation()
        var remaining = content[...].drop(while: \.isWhitespace)
        var partNumber = 0
        while !remaining.isEmpty {
            try Task.checkCancellation()
            let part = remaining.prefix(1200)
            let end = part.endIndex == remaining.endIndex ? part.endIndex :
                (part.suffix(300).lastIndex(where: \.isWhitespace) ?? part.endIndex)
            let body = remaining[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                partNumber += 1
                passages.append(Passage(id: passages.count, fileIndex: file, page: page, part: partNumber, body: body))
            }
            remaining = remaining[end...].drop(while: \.isWhitespace)
        }
    }

    static func read(_ files: [URL]) throws -> Self {
        guard (1...fileLimit).contains(files.count), Set(files).count == files.count else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        var passages: [Passage] = []
        var bytesLeft = 32 << 20
        var textLeft = 4 << 20
        var pages = 0
        func append(_ content: String, file: Int, page: Int?) throws {
            textLeft -= content.utf8.count
            guard textLeft >= 0 else { throw CocoaError(.fileReadTooLarge) }
            try split(content, file: file, page: page, into: &passages)
        }
        for (file, url) in files.enumerated() {
            try Task.checkCancellation()
            let before = passages.count
            if url.pathExtension.lowercased() == "pdf" {
                try ChatStorage.validateAttachment(url, extensions: ["pdf"])
                let data = try ChatStorage.readFile(url, limit: bytesLeft)
                bytesLeft -= data.count
                guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.allowsCopying,
                      pdf.pageCount > 0 else { throw CocoaError(.fileReadUnsupportedScheme) }
                guard pdf.pageCount <= 500 - pages else { throw CocoaError(.fileReadTooLarge) }
                pages += pdf.pageCount
                for index in 0..<pdf.pageCount {
                    try Task.checkCancellation()
                    let value = autoreleasepool { pdf.page(at: index)?.string ?? "" }
                    try append(value, file: file, page: index + 1)
                }
            } else {
                let value = try ChatStorage.readText(url, limit: min(textLeft, bytesLeft))
                bytesLeft -= value.utf8.count
                try append(value, file: file, page: nil)
            }
            guard passages.count > before else { throw CocoaError(.fileReadCorruptFile) }
        }
        return Self(passages: passages, pageCount: pages)
    }

    func matching(_ query: String, file: Int? = nil) -> [Passage] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return passages.filter {
            !Task.isCancelled && (file == nil || file == $0.fileIndex) &&
                (value.isEmpty || $0.body.localizedStandardContains(value))
        }
    }
}

struct DocumentReview: View {
    private struct Search: Equatable, Sendable {
        let query: String
        let file: Int?
    }

    enum Source: Sendable {
        case files([URL]), project([LocalProject.Note])

        var names: [String] {
            switch self {
            case .files(let urls): urls.map(\.lastPathComponent)
            case .project(let notes): notes.map(\.name)
            }
        }

        func read() throws -> DocumentExcerpts {
            switch self {
            case .files(let urls): try DocumentExcerpts.read(urls)
            case .project(let notes): try DocumentExcerpts.project(notes)
            }
        }
    }
    let source: Source
    @ViewState private var fileFilter: Int?
    @ObservedObject var runtime: Runtime
    var inserted: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @ViewState private var document: DocumentExcerpts?
    @ViewState private var failure = ""
    @ViewState var query = ""
    @ViewState private var matches: [DocumentExcerpts.Passage] = []
    @ViewState private var completed: Search?
    @ViewState private var excerpt = ""
    private var search: Search {
        Search(query: query.trimmingCharacters(in: .whitespacesAndNewlines), file: fileFilter)
    }

    var body: some View {
        let files = source.names
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("Local sources", "Локальные источники"), systemImage: "doc.text.magnifyingglass").font(.headline)
                Spacer()
                if files.count > 1 {
                    Picker(text("Source", "Источник"), selection: $fileFilter) {
                        Text(text("All files", "Все файлы") + " · \(files.count)").tag(nil as Int?)
                        ForEach(files.indices, id: \.self) { i in
                            Text("#\(i + 1) · \(files[i])").tag(Optional(i))
                        }
                    }.labelsHidden().frame(maxWidth: 280)
                } else if let file = files.first {
                    Text(verbatim: file).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            if let document {
                TextField(text("Find a phrase in the selected files", "Найти фразу в выбранных файлах"), text: $query)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    if document.pageCount > 0 { Text(text("PDF pages: ", "Страниц PDF: ") + "\(document.pageCount)") }
                    Spacer()
                    if completed == search {
                        Text(text("Passages: ", "Фрагментов: ") + "\(matches.count)")
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }.font(.caption).foregroundStyle(.secondary)
                List(completed == search ? matches : []) { passage in
                    Button {
                        guard completed == search else { return }
                        excerpt += (excerpt.isEmpty ? "" : "\n\n") + passage.excerpt
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(passage.source, systemImage: "plus.circle").foregroundStyle(.orange)
                                if files.count > 1 {
                                    Text(verbatim: files[passage.fileIndex]).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            Text(passage.preview(search.query))
                                .lineLimit(3).multilineTextAlignment(.leading)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.listStyle(.bordered).overlay {
                    if completed == search && matches.isEmpty {
                        Text(text("No matching passages", "Фрагменты не найдены")).foregroundStyle(.secondary)
                    }
                }
                Text(excerpt.utf8.count > runtime.remainingExcerptBytes || runtime.remainingExcerptBytes == 0 ?
                     DocumentExcerpts.limitHint(runtime.remainingExcerptBytes) :
                     text("Select passages above, then review the text. File names stay out of the draft.",
                          "Выберите фрагменты и проверьте текст. Имена файлов в черновик не попадут."))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $excerpt).font(.body.monospaced()).frame(height: 124)
            } else if !failure.isEmpty {
                Text(failure).foregroundStyle(.secondary)
                Spacer()
            } else {
                ProgressView(text("Reading on this Mac…", "Читаю на этом Mac…"))
                Spacer()
            }
            HStack {
                Button(text("Cancel", "Отменить")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                let bytes = excerpt.utf8.count
                Text("\(bytes) / \(runtime.remainingExcerptBytes) B").font(.caption.monospacedDigit())
                    .foregroundStyle(bytes > runtime.remainingExcerptBytes ? Color.orange : .secondary)
                Button(text("Insert in draft", "Вставить в черновик")) {
                    if runtime.insertExcerpt(excerpt) { dismiss(); inserted() }
                }.buttonStyle(.borderedProminent)
                    .disabled(bytes > runtime.remainingExcerptBytes || excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                               runtime.asking || runtime.pendingQuestion != nil || runtime.dictating)
            }
        }.padding(20).frame(width: 580, height: 480)
            .task {
                let read = Task.detached(priority: .userInitiated) { [source] in try source.read() }
                do {
                    let result = try await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
                    guard !Task.isCancelled else { return }
                    document = result
                    if search.query.isEmpty && search.file == nil {
                        matches = result.passages
                        completed = search
                    }
                } catch CocoaError.fileReadTooLarge {
                    failure = text("Select fewer documents: up to 32 MiB, 500 PDF pages and 4 MiB of text in total.",
                                   "Выберите меньше документов: суммарно до 32 МиБ, 500 страниц PDF и 4 МиБ текста.")
                } catch {
                    if !Task.isCancelled {
                        failure = text("Choose different local files: copyable PDF or UTF-8 TXT, MD, CSV, Swift, Rust or Python. Scans without text are not supported.",
                                       "Выберите разные локальные файлы: PDF с копируемым текстом или TXT, MD, CSV, Swift, Rust, Python в UTF-8. Сканы без текста не поддерживаются.")
                    }
                }
            }
            .task(id: document == nil ? nil : search) {
                guard let document, completed != search else { return }
                let request = search
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                let job = Task.detached(priority: .userInitiated) { document.matching(request.query, file: request.file) }
                let found = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
                guard !Task.isCancelled, request == search else { return }
                matches = found
                completed = request
            }
    }
}

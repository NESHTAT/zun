import SwiftUI

// Preview-only chunks. Synthetic fence and header lines are never written back
// to the document, its versions, project copies or chat attachments.
struct DocumentPages {
    static let linesPerPage = 128
    static let bytesPerPage = 24 * 1024

    static func split(_ source: String, code: Bool) -> [String] {
        if source.utf8.count <= 32768 && source.lazy.filter({ $0.isNewline }).prefix(256).count < 256 {
            return [source]
        }
        var pages: [String] = []
        var page = "", count = 0
        var fence: String?
        var table: (header: String, columns: Int)?
        var previous = ""

        func flush() {
            if count > 0 { pages.append(page) }
            page = ""
            count = 0
        }
        func add(_ line: String) {
            if count > 0 { page += "\n" }
            page += line
            count += 1
        }
        func consume(_ line: String) {
            let marker = !code && line.hasPrefix("```")
            let markdown = !code && fence == nil && !marker
            if let active = table, !markdown || MarkdownTable.cells(line).count != active.columns {
                table = nil
            }
            var separator = false
            if markdown && table == nil && line.contains("---") && line.contains("|") {
                let columns = MarkdownTable.cells(previous).count
                if MarkdownTable.alignment(line, count: columns) != nil {
                    table = (previous + "\n" + line, columns)
                    separator = true
                }
            }
            let reserve = separator || (marker && fence == nil) ? 1 : 0
            let full = count + reserve >= linesPerPage || page.utf8.count + line.utf8.count + 1 > bytesPerPage
            if full && count > 0 {
                if separator {
                    page.removeLast(previous.count)
                    if page.last == "\n" { page.removeLast() }
                    count -= 1
                }
                flush()
                if let fence { add(fence) }
                else if separator { add(previous) }
                else if let table, table.header.utf8.count + line.utf8.count < 32768 {
                    add(table.header)
                }
            }
            add(line)
            if !code {
                if fence != nil {
                    if line.trimmingCharacters(in: .whitespaces) == "```" { fence = nil }
                } else if marker { fence = String(line.prefix(128)) }
            }
            previous = markdown ? line : ""
        }

        var line = ""
        for character in source {
            if character.isNewline {
                consume(line)
                line = ""
            } else {
                if line.utf8.count >= bytesPerPage {
                    consume(line)
                    flush()
                    if let fence { add(fence) }
                    line = ""
                }
                line.append(character)
            }
        }
        if !line.isEmpty || source.last?.isNewline == true { consume(line) }
        flush()
        return pages
    }
}

struct DocumentPreview: View {
    let source: String
    let language: String?
    @ViewState private var pages: [String] = []
    @ViewState private var index = 0

    var body: some View {
        VStack(spacing: 8) {
            if pages.count > 1 {
                HStack(spacing: 10) {
                    Button { index -= 1 } label: {
                        Image(systemName: "chevron.left").frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                        .disabled(index == 0).accessibilityLabel(text("Previous page", "Предыдущая страница"))
                        #if ZUN_WORKSPACE_TEST
                        .background(CanvasProbe(target: .previousPage))
                        #endif
                    Text(text("Page \(index + 1) of \(pages.count)", "Страница \(index + 1) из \(pages.count)"))
                        .font(.chat(13, weight: .medium)).monospacedDigit()
                        #if ZUN_WORKSPACE_TEST
                        .background(CanvasProbe(target: .page(index + 1, of: pages.count)))
                        #endif
                    Button { index += 1 } label: {
                        Image(systemName: "chevron.right").frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                        .disabled(index + 1 >= pages.count).accessibilityLabel(text("Next page", "Следующая страница"))
                        #if ZUN_WORKSPACE_TEST
                        .background(CanvasProbe(target: .nextPage))
                        #endif
                    Spacer()
                    Button(text("First", "Начало")) { index = 0 }.disabled(index == 0)
                        #if ZUN_WORKSPACE_TEST
                        .background(CanvasProbe(target: .firstPage))
                        #endif
                    Button(text("Last", "Конец")) { index = pages.count - 1 }.disabled(index + 1 >= pages.count)
                        #if ZUN_WORKSPACE_TEST
                        .background(CanvasProbe(target: .lastPage))
                        #endif
                }.buttonStyle(.borderless)
            }
            ScrollView {
                if source.isEmpty {
                    Text(text("Nothing to preview yet.", "Пока нет текста для просмотра.")).foregroundStyle(.secondary)
                } else if pages.indices.contains(index) {
                    ChatMarkup(source: pages[index], codeLanguage: language, paginated: pages.count > 1).equatable()
                        .font(.chat(15)).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
                } else {
                    ProgressView().controlSize(.small)
                }
            }.id(index)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: source) {
                index = 0
                pages = []
                let code = language != nil
                let result = await Task.detached(priority: .userInitiated) { [source] in
                    DocumentPages.split(source, code: code)
                }.value
                if !Task.isCancelled { pages = result }
            }
    }
}

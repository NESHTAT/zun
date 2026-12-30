import SwiftUI

private typealias CopyState<Value> = SwiftUI.State<Value>

struct CopyButton: View {
    let value: String
    let title: String
    var labeled = false
    @CopyState private var feedback: UUID?
    @CopyState private var failed = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        let result = failed ? text("Copy failed", "Не удалось скопировать") : text("Copied", "Скопировано")
        Button {
            let board = NSPasteboard.general
            board.clearContents()
            failed = !board.setString(value, forType: .string)
            feedback = UUID()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: feedback == nil ? "doc.on.doc" : (failed ? "exclamationmark.triangle" : "checkmark"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(feedback == nil ? (labeled ? Color.primary.opacity(0.8) : Color.secondary)
                                     : (failed ? Color.orange : Color.green))
                    .frame(width: labeled ? 16 : 30, height: 30)
                if labeled {
                    Text(text("Copy", "Копировать")).font(.chat(12, weight: .medium)).fixedSize()
                }
            }.padding(.horizontal, labeled ? 7 : 0).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(feedback == nil ? title : result)
        .accessibilityLabel(title).accessibilityValue(feedback == nil ? "" : result)
        .animation(reducedMotion ? nil : .easeOut(duration: 0.15), value: feedback)
        .onChange(of: value) { feedback = nil }
        .task(id: feedback) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            feedback = nil
        }
    }
}

struct ChatMarkup: View, Equatable {
    let source: String
    var codeLanguage: String? = nil
    var streaming = false
    var paginated = false
    enum Block: Equatable {
        case line(String), code(String, String), openCode(String, String), table(MarkdownTable)
        case notation(String, NotationView.Content)
    }

    var body: some View {
        let parts = blocks()
        VStack(alignment: .leading, spacing: 5) {
            ForEach(parts.indices, id: \.self) { i in
                MarkupBlock(block: parts[i], paginated: paginated).equatable()
                    .modifier(BlockEntrance(enabled: streaming))
            }
        }.textSelection(.enabled)
    }
}

private struct BlockEntrance: ViewModifier {
    let enabled: Bool
    @ViewState private var shown = false

    func body(content: Content) -> some View {
        content.opacity(enabled && !shown ? 0.65 : 1)
            .onAppear {
                guard enabled, !shown else { return }
                withAnimation(.easeOut(duration: 0.14)) { shown = true }
            }
    }
}

// Keep completed blocks independent of the growing tail and its display clock.
private struct MarkupBlock: View, Equatable {
    let block: ChatMarkup.Block
    let paginated: Bool

    var body: some View {
        switch block {
        case .line(let s): prose(s)
        case .notation(let source, let content): NotationView(source: source, content: content)
        case .code(let language, let code), .openCode(let language, let code):
            CodeBlock(language: language, code: code, highlight: block == .code(language, code))
        case .table(let table):
            let rows = table.rows
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "tablecells").accessibilityHidden(true)
                    Text(paginated ? text("Table on this page", "Таблица на странице") : text("Table", "Таблица"))
                        .font(.chat(12, weight: .medium)).lineLimit(1)
                    Text("\(rows.count - 1) × \(table.columns.count)").font(.chat(12)).monospacedDigit()
                        .foregroundStyle(.primary.opacity(0.75))
                    let value = rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
                    let title = paginated ? text("Copy table on this page", "Скопировать таблицу на этой странице")
                        : text("Copy table", "Скопировать таблицу")
                    ViewThatFits(in: .horizontal) {
                        CopyButton(value: value, title: title, labeled: true)
                        CopyButton(value: value, title: title)
                    }
                }
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                        ForEach(rows.indices, id: \.self) { r in
                            GridRow {
                                ForEach(rows[r].indices, id: \.self) { c in
                                    let column = table.columns[c]
                                    inline(rows[r][c]).font(.chat(14, weight: r == 0 ? .semibold : .regular))
                                        .monospacedDigit()
                                        .multilineTextAlignment(column == .right ? .trailing : column == .center ? .center : .leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: 260, alignment: column.alignment)
                                        .padding(.horizontal, 14).padding(.vertical, 9)
                                        .gridColumnAlignment(column.alignment.horizontal)
                                        .accessibilityLabel(Text(verbatim: r == 0 ? rows[r][c] : "\(rows[0][c]): \(rows[r][c])"))
                                }
                            }
                            .background(.primary.opacity(r == 0 ? 0.055 : r.isMultiple(of: 2) ? 0.022 : 0))
                            if r < rows.count - 1 { Divider().gridCellUnsizedAxes(.horizontal) }
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
                }.padding(.vertical, 5)
            }
        }
    }

    @ViewBuilder private func prose(_ line: String) -> some View {
        let level = line.prefix(while: { $0 == "#" }).count
        if line.isEmpty {
            Color.clear.frame(height: 3)
        } else if (1...3).contains(level), line.dropFirst(level).first == " " {
            inline(String(line.dropFirst(level + 1)))
                .font(.chat(level == 1 ? 25 : level == 2 ? 21 : 18, weight: .semibold))
                .tracking(-0.4).padding(.top, 8).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
        } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text("•").foregroundStyle(.secondary)
                inline(String(line.dropFirst(2)))
            }.padding(.leading, 6)
        } else if line.hasPrefix("> ") {
            inline(String(line.dropFirst(2))).foregroundStyle(.secondary).padding(.leading, 14)
                .overlay(alignment: .leading) { Capsule().fill(.secondary.opacity(0.45)).frame(width: 3) }
        } else if line == "---" {
            Divider().padding(.vertical, 7)
        } else {
            inline(line)
        }
    }

    private func inline(_ s: String) -> Text {
        guard s.utf8.count <= 2048 else { return Text(verbatim: s) }
        let rendered = MathPart.inlineRuns(s)
        if rendered.contains("$") || rendered.contains("[") || rendered.contains("<") { return Text(verbatim: rendered) }
        guard var value = try? AttributedString(markdown: rendered, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return Text(verbatim: rendered) }
        value.link = nil
        return Text(value)
    }

}

private struct CodeBlock: View {
    let language: String
    let code: String
    let highlight: Bool
    @CopyState private var wrap = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let label = text("Wrap lines", "Перенос строк")
        let value = highlight ? CodePreview.render(code, language: language, dark: scheme == .dark) : AttributedString(code)
        let snippet = Text(value).font(.system(size: 14, design: .monospaced)).lineSpacing(5)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left.forwardslash.chevron.right").accessibilityHidden(true)
                Text(verbatim: language.isEmpty ? text("Code", "Код") : language).lineLimit(1)
                Spacer()
                ViewThatFits(in: .horizontal) {
                    actions(label, labeled: true)
                    actions(label, labeled: false)
                }
            }.font(.chat(12, weight: .medium)).padding(.leading, 15).padding(.trailing, 7)
                .padding(.vertical, 3).background(.primary.opacity(0.04))
            if wrap {
                snippet.fixedSize(horizontal: false, vertical: true).padding(15)
            } else {
                ScrollView(.horizontal) { snippet.fixedSize().padding(15) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.background(Color(white: scheme == .dark ? 0.065 : 0.956))
            .clipShape(RoundedRectangle(cornerRadius: 14)).padding(.vertical, 6)
    }

    private func actions(_ label: String, labeled: Bool) -> some View {
        HStack(spacing: 4) {
            Toggle(isOn: $wrap) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.turn.down.left").frame(width: 16)
                    if labeled { Text(text("Wrap", "Перенос")) }
                }.padding(.horizontal, 7).frame(height: 30)
                    .background(.primary.opacity(wrap ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
            }.toggleStyle(.button).buttonStyle(.plain)
                .accessibilityLabel(label).help(label)
            CopyButton(value: code, title: text("Copy code", "Скопировать код"), labeled: labeled)
        }.fixedSize()
    }
}

struct MarkdownTable: Equatable {
    enum Column: Equatable {
        case left, center, right
        var alignment: Alignment {
            switch self {
            case .left: .leading
            case .center: .center
            case .right: .trailing
            }
        }
    }
    let rows: [[String]]
    let columns: [Column]

    static func cells(_ line: String) -> [String] {
        guard line.contains("|") else { return [] }
        var input = line.trimmingCharacters(in: .whitespaces)[...]
        if input.first == "|" { input.removeFirst() }
        var cells: [String] = [], value = ""
        while let c = input.popFirst() {
            if c == "\\", input.first == "|" || input.first == "\\" {
                if input.first == "\\" { value.append(c) }
                value.append(input.removeFirst())
            } else if c == "|" {
                cells.append(value.trimmingCharacters(in: .whitespaces))
                guard cells.count <= 10 else { return [] }
                value = ""
            } else { value.append(c) }
        }
        if !value.isEmpty { cells.append(value.trimmingCharacters(in: .whitespaces)) }
        return cells
    }

    static func alignment(_ separator: String, count: Int) -> [Column]? {
        guard (2...10).contains(count) else { return nil }
        let tokens = cells(separator)
        guard tokens.count == count else { return nil }
        var result: [Column] = []
        for token in tokens {
            var dashes = token[...]
            let left = dashes.first == ":", right = dashes.last == ":"
            if left { dashes = dashes.dropFirst() }
            if right { dashes = dashes.dropLast() }
            guard dashes.count >= 3, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(right ? (left ? .center : .right) : .left)
        }
        return result
    }
}

extension ChatMarkup {
    func blocks() -> [Block] {
        if let codeLanguage { return [.code(codeLanguage, source)] }
        guard source.utf8.count <= 32768 else { return [.line(source)] }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.count <= 256 else { return [.line(source)] }
        var result: [Block] = [], i = 0
        while i < lines.count {
            let line = lines[i], head = MarkdownTable.cells(line)
            i += 1
            if line.hasPrefix("```") {
                let start = i
                while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces) != "```" { i += 1 }
                let language = String(line.dropFirst(3))
                let code = lines[start..<i].joined(separator: "\n")
                let tag = language.trimmingCharacters(in: .whitespaces).lowercased()
                if i == lines.count { result.append(.openCode(language, code)) }
                else if tag == "mermaid", let flow = FlowChain.parse(code) {
                    result.append(.notation(code, .flow(flow)))
                } else if ["math", "latex"].contains(tag), let part = MathPart.parse(code) {
                    result.append(.notation(code, .formula(part)))
                } else { result.append(.code(language, code)) }
                i += 1
            } else if line == "$$" || line == #"\["# {
                let end = line == "$$" ? "$$" : #"\]"#
                let start = i
                while i < lines.count && lines[i] != end && !lines[i].hasPrefix("```") { i += 1 }
                let value = lines[start..<i].joined(separator: "\n")
                if i < lines.count, lines[i] == end {
                    i += 1
                    if let part = MathPart.parse(value) { result.append(.notation(value, .formula(part))) }
                    else { result.append(.line(lines[(start - 1)..<i].joined(separator: "\n"))) }
                } else { result.append(.line(lines[(start - 1)..<i].joined(separator: "\n"))) }
            } else if line.hasPrefix("$"), line.hasSuffix("$"), line.count > 2 {
                let n = line.hasPrefix("$$") && line.hasSuffix("$$") ? 2 : 1
                let value = String(line.dropFirst(n).dropLast(n))
                if let part = MathPart.parse(value) { result.append(.notation(value, .formula(part))) }
                else { result.append(.line(line)) }
            } else if i < lines.count, let columns = MarkdownTable.alignment(lines[i], count: head.count) {
                var rows = [head]
                i += 1
                while i < lines.count && !lines[i].hasPrefix("```") {
                    let row = MarkdownTable.cells(lines[i])
                    guard row.count == head.count else { break }
                    rows.append(row); i += 1
                }
                result.append(.table(MarkdownTable(rows: rows, columns: columns)))
            } else { result.append(.line(line)) }
        }
        return result
    }
}

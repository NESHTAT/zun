import SwiftUI

private typealias CopyState<Value> = SwiftUI.State<Value>

struct CopyButton: View {
    let value: String
    let title: String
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
            Image(systemName: feedback == nil ? "doc.on.doc" : (failed ? "exclamationmark.triangle" : "checkmark"))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(feedback == nil ? Color.secondary : (failed ? Color.orange : Color.green))
                .frame(width: 30, height: 30).contentShape(Rectangle())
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
    enum Block: Equatable {
        case line(String), code(String, String), openCode(String, String), table([[String]])
        case notation(String, NotationView.Content)
    }

    var body: some View {
        let parts = blocks()
        VStack(alignment: .leading, spacing: 5) {
            ForEach(parts.indices, id: \.self) { i in
                MarkupBlock(block: parts[i]).equatable()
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

    var body: some View {
        switch block {
        case .line(let s): prose(s)
        case .notation(let source, let content): NotationView(source: source, content: content)
        case .code(let language, let code), .openCode(let language, let code):
            CodeBlock(language: language, code: code, highlight: block == .code(language, code))
        case .table(let rows):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    CopyButton(value: rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"),
                               title: text("Copy table", "Скопировать таблицу"))
                    Text(text("Table", "Таблица")).font(.chat(12, weight: .medium)).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                        ForEach(rows.indices, id: \.self) { r in
                            GridRow {
                                ForEach(rows[r].indices, id: \.self) { c in
                                    inline(rows[r][c]).font(.chat(14, weight: r == 0 ? .semibold : .regular))
                                        .fixedSize()
                                        .padding(.horizontal, 14).padding(.vertical, 9)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .accessibilityLabel(Text(verbatim: r == 0 ? rows[r][c] : "\(rows[0][c]): \(rows[r][c])"))
                                }
                            }
                            .background(.primary.opacity(r == 0 ? 0.055 : 0))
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
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                Text(verbatim: language.isEmpty ? text("Code", "Код") : language).lineLimit(1)
                Spacer()
                Toggle(isOn: $wrap) { Image(systemName: "return").frame(width: 28, height: 30) }
                    .toggleStyle(.button).buttonStyle(.borderless)
                    .foregroundStyle(wrap ? Color.primary : Color.secondary)
                    .accessibilityLabel(label).help(label)
                CopyButton(value: code, title: text("Copy code", "Скопировать код"))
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
}

extension ChatMarkup {
    func blocks() -> [Block] {
        if let codeLanguage { return [.code(codeLanguage, source)] }
        guard source.utf8.count <= 32768 else { return [.line(source)] }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.count <= 256 else { return [.line(source)] }
        func cells(_ s: String) -> [String] {
            guard s.contains("|") else { return [] }
            var row = s.trimmingCharacters(in: .whitespaces)
            if row.hasPrefix("|") { row.removeFirst() }
            if row.hasSuffix("|") { row.removeLast() }
            return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        var result: [Block] = [], i = 0
        while i < lines.count {
            let line = lines[i], head = cells(line)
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
            } else if (2...10).contains(head.count), i < lines.count, cells(lines[i]).count == head.count,
                      cells(lines[i]).allSatisfy({ $0.range(of: "^:?-{3,}:?$", options: .regularExpression) != nil }) {
                var rows = [head]
                i += 1
                while i < lines.count && !lines[i].hasPrefix("```") && cells(lines[i]).count == head.count {
                    rows.append(cells(lines[i])); i += 1
                }
                result.append(.table(rows))
            } else { result.append(.line(line)) }
        }
        return result
    }
}

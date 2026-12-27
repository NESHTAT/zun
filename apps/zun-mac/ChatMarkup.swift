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

struct ChatMarkup: View {
    let source: String
    var codeLanguage: String? = nil
    @Environment(\.colorScheme) private var scheme
    enum Block { case line(String), code(String, String), table([[String]]) }

    var body: some View {
        let parts = blocks()
        VStack(alignment: .leading, spacing: 5) {
            ForEach(parts.indices, id: \.self) { i in
                switch parts[i] {
                case .line(let s): prose(s)
                case .code(let language, let code):
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(verbatim: language.isEmpty ? text("Code", "Код") : language)
                                .font(.chat(12, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                            Spacer()
                            CopyButton(value: code, title: text("Copy code", "Скопировать код"))
                        }.padding(.leading, 15).padding(.trailing, 7).padding(.vertical, 3)
                            .background(.primary.opacity(0.035))
                        ScrollView(.horizontal) {
                            Text(CodePreview.render(code, language: language, dark: scheme == .dark))
                                .font(.system(size: 14, design: .monospaced))
                                .lineSpacing(5).fixedSize().padding(15)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.background(.primary.opacity(0.035))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.08)))
                        .padding(.vertical, 6)
                case .table(let rows):
                    ScrollView(.horizontal) {
                        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                            ForEach(rows.indices, id: \.self) { r in
                                GridRow {
                                    ForEach(rows[r].indices, id: \.self) { c in
                                        inline(rows[r][c]).font(.chat(14, weight: r == 0 ? .semibold : .regular))
                                            .padding(.horizontal, 14).padding(.vertical, 9)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .accessibilityLabel(Text(verbatim: r == 0 ? rows[r][c] : "\(rows[0][c]): \(rows[r][c])"))
                                    }
                                }
                                .background(.primary.opacity(r == 0 ? 0.055 : 0))
                                if r < rows.count - 1 {
                                    Divider().gridCellUnsizedAxes(.horizontal)
                                }
                            }
                        }.clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
                    }.padding(.vertical, 5)
                }
            }
        }.textSelection(.enabled)
    }

    @ViewBuilder private func prose(_ line: String) -> some View {
        let level = line.prefix(while: { $0 == "#" }).count
        if line.isEmpty {
            Color.clear.frame(height: 3)
        } else if (1...3).contains(level), line.dropFirst(level).first == " " {
            inline(String(line.dropFirst(level + 1)))
                .font(.chat(level == 1 ? 22 : level == 2 ? 19 : 17, weight: .semibold))
                .tracking(-0.4).padding(.vertical, 4)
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
        let d = s.hasPrefix("$$") ? "$$" : "$"
        if s.hasPrefix(d), s.hasSuffix(d), s.count > d.count * 2 {
            let math = String(s.dropFirst(d.count).dropLast(d.count))
            if !math.contains("$") {
                return Text(verbatim: math.replacingOccurrences(of: "\\times", with: "×")
                    .replacingOccurrences(of: "\\pi", with: "π")
                    .replacingOccurrences(of: #"\^2(?!\d)"#, with: "²", options: .regularExpression)).italic()
            }
        }
        guard !s.contains("["), !s.contains("<"),
              var value = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return Text(verbatim: s) }
        value.link = nil
        return Text(value)
    }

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
                result.append(.code(String(line.dropFirst(3)), lines[start..<i].joined(separator: "\n")))
                i += 1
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

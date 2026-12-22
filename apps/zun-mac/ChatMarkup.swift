import SwiftUI

struct ChatMarkup: View {
    let source: String
    enum Block { case line(String), code(String, String), table([[String]]) }

    var body: some View {
        let parts = blocks()
        VStack(alignment: .leading, spacing: 5) {
            ForEach(parts.indices, id: \.self) { i in
                switch parts[i] {
                case .line(let s): inline(s)
                case .code(let language, let code):
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(verbatim: language.isEmpty ? text("Code", "Код") : language)
                                .font(.caption.bold()).lineLimit(1)
                            Spacer()
                            Button(text("Copy code", "Скопировать код"), systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(code, forType: .string)
                            }.buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                                .help(text("Copy code", "Скопировать код")).controlSize(.large)
                        }.padding(.horizontal, 15).padding(.vertical, 8)
                        Divider()
                        ScrollView(.horizontal) {
                            Text(verbatim: code).font(.system(size: 14, design: .monospaced))
                                .fixedSize().padding(15)
                        }
                    }.background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
                        .padding(.vertical, 6)
                case .table(let rows):
                    ScrollView(.horizontal) {
                        Grid(alignment: .leading) {
                            ForEach(rows.indices, id: \.self) { r in
                                GridRow {
                                    ForEach(rows[r].indices, id: \.self) { c in
                                        inline(rows[r][c]).bold(r == 0).padding(4)
                                            .accessibilityLabel(Text(verbatim: r == 0 ? rows[r][c] : "\(rows[0][c]): \(rows[r][c])"))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }.textSelection(.enabled)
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
        guard source.utf8.count <= 32768 else { return [.line(source)] }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.count <= 256 else { return [.line(source)] }
        func cells(_ s: String) -> [String] {
            guard s.contains("|") else { return [] }
            return s.trimmingCharacters(in: CharacterSet(charactersIn: "| ")).components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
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

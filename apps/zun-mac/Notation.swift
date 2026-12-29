import SwiftUI

// A deliberately small, offline subset. Reject the entire expression on
// unknown syntax rather than dropping a term from the displayed equation.
indirect enum MathPart: Equatable {
    case literal(String), row([MathPart]), fraction(MathPart, MathPart), root(MathPart)
    case script(MathPart, upper: Bool)

    static func parse(_ source: String) -> MathPart? {
        guard source.utf8.count <= 1024, source.contains(where: { !$0.isWhitespace }) else { return nil }
        var parser = FormulaParser(input: source[...])
        return parser.row(depth: 0)
    }

    // Keep inline runs in the paragraph's own font and line layout.
    var inlineValue: String? {
        switch self {
        case .literal(let value): return value
        case .row(let parts):
            var value = ""
            for part in parts {
                guard let run = part.inlineValue else { return nil }
                value += run
            }
            return value
        case .script(let part, let upper):
            guard let run = part.inlineValue else { return nil }
            let digits = Array(upper ? "⁰¹²³⁴⁵⁶⁷⁸⁹" : "₀₁₂₃₄₅₆₇₈₉")
            var value = ""
            for c in run {
                guard c.isASCII, let digit = c.wholeNumberValue else { return nil }
                value.append(digits[digit])
            }
            return value
        default: return nil
        }
    }

    static func inlineRuns(_ source: String) -> String {
        guard source.contains("$"), !source.contains("`"), !source.contains(#"\$"#) else { return source }
        let runs = source.components(separatedBy: "$")
        guard runs.count % 2 == 1, runs.count <= 33 else { return source }
        var result = runs[0]
        for i in stride(from: 1, to: runs.count, by: 2) {
            let term = runs[i]
            guard term.first?.isWhitespace == false, term.last?.isWhitespace == false,
                  !term.contains("$"), let value = parse(term)?.inlineValue else { return source }
            result += value + runs[i + 1]
        }
        return result
    }
}

private struct FormulaParser {
    var input: Substring
    var remaining = 128
    static let commands = [
        "alpha":"α", "beta":"β", "gamma":"γ", "delta":"δ", "Delta":"Δ", "theta":"θ",
        "lambda":"λ", "mu":"μ", "pi":"π", "sigma":"σ", "omega":"ω", "phi":"φ",
        "times":"×", "cdot":"·", "pm":"±", "div":"÷", "le":"≤", "ge":"≥", "neq":"≠",
        "leq":"≤", "geq":"≥", "approx":"≈", "infty":"∞", "to":"→", "sum":"∑",
        "int":"∫", "sin":"sin", "cos":"cos", "log":"log", "ln":"ln", "lim":"lim"
    ]

    mutating func group(_ depth: Int) -> MathPart? {
        input = input.drop(while: \.isWhitespace)
        guard input.popFirst() == "{" else { return nil }
        return row(depth: depth + 1)
    }

    mutating func row(depth: Int) -> MathPart? {
        guard depth <= 6 else { return nil }
        var parts: [MathPart] = []
        var plain = ""
        func flush() {
            if !plain.isEmpty { parts.append(.literal(plain)); plain = "" }
        }
        while let c = input.popFirst() {
            remaining -= 1
            guard remaining >= 0 else { return nil }
            switch c {
            case "}":
                flush()
                guard depth > 0, !parts.isEmpty else { return nil }
                return .row(parts)
            case "\\":
                let name = String(input.prefix(while: \.isLetter))
                input = input.dropFirst(name.count)
                if let symbol = Self.commands[name] { plain += symbol }
                else if name == "frac" {
                    flush()
                    guard let a = group(depth), let b = group(depth) else { return nil }
                    parts.append(.fraction(a, b))
                } else if name == "sqrt" {
                    flush()
                    guard let value = group(depth) else { return nil }
                    parts.append(.root(value))
                } else { return nil }
            case "^", "_":
                flush()
                guard !parts.isEmpty else { return nil }
                if case .script = parts.last { return nil }
                let value: MathPart
                if input.first == "{" {
                    guard let term = group(depth) else { return nil }
                    value = term
                } else if let next = input.popFirst(), next.isLetter || next.isNumber {
                    value = .literal(String(next))
                } else { return nil }
                parts.append(.script(value, upper: c == "^"))
            case "{", "$", "&", "%", "#", "~": return nil
            case "-": plain += "−"
            default: plain.append(c.isNewline ? " " : c)
            }
        }
        flush()
        guard depth == 0, !parts.isEmpty else { return nil }
        return .row(parts)
    }
}

private struct FormulaView: View {
    let part: MathPart
    let size: CGFloat
    private func child(_ value: MathPart, scale: CGFloat = 1) -> AnyView {
        AnyView(FormulaView(part: value, size: max(11, size * scale)))
    }

    var body: some View {
        switch part {
        case .literal(let value):
            Text(verbatim: value).font(.system(size: size, design: .serif))
        case .row(let parts):
            HStack(spacing: 0) {
                ForEach(parts.indices, id: \.self) { i in child(parts[i]) }
            }
        case .fraction(let top, let bottom):
            VStack(spacing: 3) {
                child(top, scale: 0.9)
                Rectangle().frame(height: 1)
                child(bottom, scale: 0.9)
            }.fixedSize().padding(.horizontal, 4)
        case .root(let value):
            HStack(spacing: 0) {
                Text("√").font(.system(size: size * 1.3, design: .serif))
                child(value).padding(.horizontal, 2).padding(.top, 2)
                    .overlay(alignment: .top) { Rectangle().frame(height: 1) }
            }
        case .script(let value, let upper):
            child(value, scale: 0.7).padding(upper ? .bottom : .top, size * 0.65)
        }
    }
}

struct FlowChain: Equatable {
    let vertical: Bool
    let labels: [String]

    static func parse(_ source: String) -> Self? {
        guard source.utf8.count <= 4096 else { return nil }
        let lines = source.split(whereSeparator: { $0.isNewline || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let header = lines.first?.split(whereSeparator: \.isWhitespace), header.count == 2,
              ["graph", "flowchart"].contains(header[0]), ["LR", "TD", "TB"].contains(header[1]) else { return nil }
        var ids: [String] = []
        var names: [String: String] = [:]
        for line in lines.dropFirst() {
            let nodes = line.components(separatedBy: "-->")
            guard nodes.count >= 2 else { return nil }
            for (index, node) in nodes.enumerated() {
                let token = node.trimmingCharacters(in: .whitespaces)
                let id = String(token.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                guard !id.isEmpty, id.count <= 48 else { return nil }
                let tail = token.dropFirst(id.count)
                if !tail.isEmpty {
                    guard tail.first == "[", tail.last == "]" else { return nil }
                    let name = String(tail.dropFirst().dropLast())
                    guard !name.isEmpty, name.count <= 64, !name.contains(where: { "[]<>".contains($0) }),
                          names[id] == nil || names[id] == name else { return nil }
                    names[id] = name
                }
                if index == 0 && !ids.isEmpty {
                    guard id == ids.last else { return nil }
                } else {
                    guard ids.count < 12, !ids.contains(id) else { return nil }
                    ids.append(id)
                }
            }
        }
        guard ids.count > 1 else { return nil }
        return Self(vertical: header[1] != "LR", labels: ids.map { names[$0] ?? $0 })
    }
}

struct NotationView: View {
    enum Content: Equatable { case formula(MathPart), flow(FlowChain) }
    let source: String
    let content: Content
    @ViewState private var raw = false
    @ScaledMetric private var size: CGFloat = 21

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.chat(12, weight: .medium))
                Spacer()
                Button(raw ? text("Preview", "Просмотр") : text("Source", "Исходник")) { raw.toggle() }
                    .buttonStyle(.borderless).font(.chat(12))
                    #if ZUN_WORKSPACE_TEST
                    .background(CanvasProbe(target: .notation(raw: raw)))
                    #endif
                CopyButton(value: source, title: text("Copy source", "Скопировать исходник"))
            }
            ScrollView(.horizontal) {
                Group {
                    if raw {
                        Text(verbatim: source).font(.system(size: 13, design: .monospaced))
                    } else {
                        switch content {
                        case .formula(let part):
                            FormulaView(part: part, size: size).accessibilityElement(children: .ignore)
                                .accessibilityLabel(Text(verbatim: source))
                        case .flow(let flow):
                            let layout = flow.vertical ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
                            layout {
                                ForEach(flow.labels.indices, id: \.self) { i in
                                    if i > 0 {
                                        Image(systemName: flow.vertical ? "arrow.down" : "arrow.right")
                                            .font(.system(size: 13)).accessibilityHidden(true)
                                    }
                                    Text(verbatim: flow.labels[i]).font(.chat(14, weight: .medium))
                                        .padding(.horizontal, 14).padding(.vertical, 10)
                                        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                                }
                            }.accessibilityElement(children: .ignore)
                                .accessibilityLabel(Text(verbatim: flow.labels.joined(separator: " → ")))
                        }
                    }
                }.fixedSize().padding(.vertical, 6)
            }.defaultScrollAnchor(.leading)
        }.padding(.horizontal, 14).padding(.vertical, 8)
            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
            .padding(.vertical, 5).onChange(of: source) { raw = false }
    }

    private var title: String {
        switch content {
        case .formula: text("Formula", "Формула")
        case .flow: text("Diagram", "Схема")
        }
    }
}

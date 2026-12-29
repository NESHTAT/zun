import SwiftUI

// Local, display-only tokenization. Always copy and save the original source.
enum CodePreview {
    private static let swift: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "continue", "default",
        "defer", "do", "else", "enum", "extension", "false", "fileprivate", "final", "for", "func",
        "guard", "if", "import", "in", "init", "is", "let", "mutating", "nil", "private", "protocol",
        "public", "repeat", "return", "self", "some", "static", "struct", "switch", "throw", "throws",
        "true", "try", "var", "where", "while"
    ]
    private static let rust: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "false",
        "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref",
        "return", "self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while"
    ]
    private static let python: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif",
        "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is",
        "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "True", "try", "while",
        "with", "yield"
    ]

    private static func scanner(_ comment: String) -> NSRegularExpression? {
        // Prefer quoted strings over comment markers inside them. Keep matches line-bounded.
        try? NSRegularExpression(pattern: comment + #"|"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'|\b\d+(?:\.\d+)?\b|\b[A-Za-z_]\w*\b"#)
    }
    private static let slash = scanner(#"//[^\r\n]*"#)
    private static let hash = scanner("#[^\r\n]*")

    static func render(_ source: String, language: String, dark: Bool) -> AttributedString {
        let keywords: Set<String>
        let scanner: NSRegularExpression?
        switch language.trimmingCharacters(in: .whitespaces).lowercased() {
        case "swift": keywords = swift; scanner = slash
        case "rs", "rust": keywords = rust; scanner = slash
        case "py", "python": keywords = python; scanner = hash
        default: return AttributedString(source)
        }
        guard source.utf8.count <= 32768, let scanner else { return AttributedString(source) }
        var result = AttributedString()
        var cursor = source.startIndex
        for match in scanner.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range, in: source) else { continue }
            let token = source[range]
            let color: Color
            switch token.first {
            case "#", "/": color = dark ? .gray : Color(white: 0.39)
            case "\"", "'": color = dark ? .mint : Color(red: 0, green: 0.4, blue: 0.29)
            case let digit? where digit.isNumber: color = dark ? .orange : Color(red: 0.53, green: 0.31, blue: 0.1)
            default:
                guard keywords.contains(String(token)) else { continue }
                color = dark ? Color(red: 0.88, green: 0.73, blue: 0.87) : Color(red: 0.46, green: 0.19, blue: 0.46)
            }
            result.append(AttributedString(String(source[cursor..<range.lowerBound])))
            var span = AttributedString(String(token))
            span.foregroundColor = color
            result.append(span)
            cursor = range.upperBound
        }
        result.append(AttributedString(String(source[cursor...])))
        return result
    }
}

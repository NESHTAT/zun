import SwiftUI

// Only explicit reply identities connect transcripts. Matching text alone is not a link.
struct BranchTree {
    struct Row {
        let depth: Int
        let version: Int?
        let question: String
        let reply: String
        let record: UUID?
        let current: Bool
        let selectable: Bool
    }

    private struct Node {
        let answer: Message
        let question: String
        var children: [UUID: Int] = [:]
        var ends: [UUID?] = []
    }

    let rows: [Row]

    init(answerID: UUID, messages: [Message], history: [ChatRecord]) {
        guard let start = messages.firstIndex(where: { $0.id == answerID && $0.role == "assistant" }),
              start > 0 else { rows = []; return }
        let family = messages[start].family
        var nodes: [Node] = []
        var roots: [UUID: Int] = [:]

        func add(_ path: [Message], record: UUID?) {
            guard path.indices.contains(start), path[start].family == family, path[start].role == "assistant" else { return }
            var parent: Int?
            for i in start..<path.count where path[i].role == "assistant" {
                let answer = path[i]
                let existing: Int?
                if let parent { existing = nodes[parent].children[answer.id] }
                else { existing = roots[answer.id] }
                if let existing { parent = existing; continue }
                let index = nodes.count
                nodes.append(Node(answer: answer, question: path[i - 1].role == "user" ? path[i - 1].content : ""))
                if let parent { nodes[parent].children[answer.id] = index }
                else { roots[answer.id] = index }
                parent = index
            }
            if let parent { nodes[parent].ends.append(record) }
        }
        add(messages, record: nil)
        for record in history { add(record.messages, record: record.id) }

        func older(_ a: Int, _ b: Int) -> Bool { Message.older(nodes[a].answer, nodes[b].answer) }
        var stack: [(index: Int, depth: Int, version: Int?)] = roots.values.sorted(by: older)
            .enumerated().map { ($0.element, 0, $0.offset + 1) }.reversed()
        var result: [Row] = []
        // Collapse linear runs. Iterate rather than recursing on long imported chats.
        while let (index, depth, version) = stack.popLast() {
            let node = nodes[index]
            let show = version != nil || node.children.count > 1 || !node.ends.isEmpty
            if show {
                let leaf = node.children.isEmpty && node.ends.count == 1
                result.append(Row(depth: depth, version: version, question: node.question,
                                  reply: node.answer.content, record: leaf ? node.ends[0] : nil,
                                  current: leaf && node.ends[0] == nil, selectable: leaf))
                if !leaf {
                    for record in node.ends {
                        result.append(Row(depth: depth + 1, version: nil, question: "",
                                          reply: text("No follow-up", "Без продолжения"), record: record,
                                          current: record == nil, selectable: true))
                    }
                }
            }
            for child in node.children.values.sorted(by: older).reversed() {
                stack.append((child, depth + (show ? 1 : 0), nil))
            }
        }
        rows = result
    }
}

struct BranchNavigator: View {
    let answerID: UUID
    @ObservedObject var runtime: Runtime
    let choose: (UUID) -> Void
    let close: () -> Void

    var body: some View {
        let tree = BranchTree(answerID: answerID, messages: runtime.messages, history: runtime.history)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(text("Conversation branches", "Ветки диалога"), systemImage: "arrow.triangle.branch")
                    .font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel(text("Close", "Закрыть"))
            }
            if !runtime.canBranch {
                Text(text("Finish the current turn and clear the draft to switch.",
                          "Для перехода завершите текущий запрос и освободите черновик."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(tree.rows.indices, id: \.self) { i in
                        let row = tree.rows[i]
                        HStack(spacing: 6) {
                            if row.depth > 0 {
                                Image(systemName: "arrow.turn.down.right").font(.caption).foregroundStyle(.secondary)
                            }
                            if let record = row.record {
                                Button { choose(record) } label: { content(row) }
                                    .buttonStyle(.plain).disabled(!runtime.canBranch)
                            } else { content(row) }
                        }.padding(.leading, CGFloat(min(row.depth, 6)) * 12)
                    }
                }
            }.frame(maxHeight: 310)
        }.padding(14).frame(width: 374)
    }

    private func content(_ row: BranchTree.Row) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if let version = row.version {
                    Text(text("Version ", "Версия ") + String(version)).font(.caption.weight(.medium)).foregroundStyle(.orange)
                }
                if !row.question.isEmpty {
                    Text(verbatim: String(row.question.prefix(140))).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(verbatim: String(row.reply.prefix(260))).lineLimit(2).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            if row.current {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.orange)
                    .accessibilityLabel(text("Current chat", "Текущий чат"))
            } else if row.selectable {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(10).background(row.current ? Color.orange.opacity(0.1) : .primary.opacity(row.selectable ? 0.045 : 0),
                                  in: RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
    }
}

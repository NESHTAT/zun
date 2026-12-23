import SwiftUI

struct UpdateNotice: View {
    let version, notes: String
    let download, later, skip: () -> Void

    private func inline(_ line: String) -> Text {
        guard var value = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnly))
        else { return Text(verbatim: line) }
        value.link = nil
        return Text(value)
    }

    @ViewBuilder private func paragraph(_ line: String) -> some View {
        let marks = line.prefix { $0 == "#" }
        if !marks.isEmpty, line.dropFirst(marks.count).first == " " {
            inline(String(line.dropFirst(marks.count + 1)))
                .font(.headline).padding(.top, 6).accessibilityAddTraits(.isHeader)
        } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("•").fontWeight(.bold).foregroundStyle(.orange).accessibilityHidden(true)
                inline(String(line.dropFirst(2)))
            }
        } else {
            inline(line)
        }
    }

    var body: some View {
        let lines = notes.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                Image(nsImage: fox).resizable().scaledToFit().frame(width: 43, height: 43)
                    .foregroundStyle(.orange).padding(10)
                    .background(.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(text("Update available", "Доступно обновление")).font(.title2.bold())
                    Text(verbatim: "ZUN \(version)").font(.body.monospacedDigit()).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 20)
            if !lines.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 11) {
                        ForEach(lines.indices, id: \.self) { i in
                            paragraph(lines[i]).fixedSize(horizontal: false, vertical: true)
                        }
                    }.lineSpacing(3).textSelection(.enabled).padding(18)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: 236)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 15))
                .padding(.horizontal, 20).padding(.bottom, 20)
            }
            Divider()
            HStack(spacing: 10) {
                Button(text("Skip Version", "Пропустить версию"), action: skip)
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Button(text("Later", "Позже"), action: later).keyboardShortcut(.cancelAction)
                Button(action: download) {
                    Label(text("Download", "Скачать"), systemImage: "arrow.down.circle.fill")
                }.buttonStyle(.borderedProminent).tint(.orange)
            }.controlSize(.large).padding(.horizontal, 24).padding(.vertical, 16)
        }.frame(width: 510)
    }
}

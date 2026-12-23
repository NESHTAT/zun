import SwiftUI

struct UpdateNotice: View {
    let release: StudioUpdate
    let download, later, skip: () -> Void
    @ObservedObject private var transfer = UpdateTransfer.shared
    private var ready: Bool { transfer.archive != nil }
    private var current: String {
        let info = Bundle.main.infoDictionary?["CFBundleGetInfoString"] as? String ?? ""
        return StudioUpdate.currentTag(info).map { String($0.dropFirst()) } ?? "ZUN"
    }

    private func step(_ number: String, _ description: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(number).font(.callout.bold()).foregroundStyle(.orange)
                .frame(width: 24, height: 24).background(.orange.opacity(0.12), in: Circle())
            Text(description).fixedSize(horizontal: false, vertical: true)
        }
    }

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
        let lines = release.notes(inRussian: Locale.preferredLanguages.first?.hasPrefix("ru") == true).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                Image(nsImage: fox).resizable().scaledToFit().frame(width: 43, height: 43)
                    .foregroundStyle(.orange).padding(10)
                    .background(.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(ready ? text("Ready to install", "Готово к установке") :
                            text("Update available", "Доступно обновление")).font(.title2.bold())
                    Text(verbatim: "\(current)  →  \(release.version)").font(.body.monospacedDigit()).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 20)
            ScrollView {
                if ready {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(text("Size and SHA-256 verified", "Размер и SHA-256 проверены"), systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green).font(.callout.weight(.medium))
                        step("1", text("Show the ZIP in Finder and double-click to unzip it.",
                                       "Покажите ZIP в Finder и дважды нажмите на него для распаковки."))
                        step("2", text("Save any open work, stop the server and quit ZUN (⌘Q).",
                                       "Сохраните нужные чаты, остановите сервер и завершите ZUN (⌘Q)."))
                        step("3", text("Drag the new ZUN.app into the folder with the old one. Choose Replace, then open ZUN.",
                                       "Перетащите новый ZUN.app в папку со старым. Выберите «Заменить» и откройте ZUN."))
                        Text(text("Your models stay in place.", "Повторно скачивать модели не нужно."))
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                } else {
                    LazyVStack(alignment: .leading, spacing: 11) {
                        ForEach(lines.indices, id: \.self) { i in
                            paragraph(lines[i]).fixedSize(horizontal: false, vertical: true)
                        }
                    }.lineSpacing(3).textSelection(.enabled).padding(18)
                }
            }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: transfer.percent != nil || !transfer.message.isEmpty ? 194 : 242)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 15))
                .padding(.horizontal, 20).padding(.bottom, 20)
            if let percent = transfer.percent {
                ProgressView(value: Double(percent), total: 100) {
                    Text(text("Downloading and verifying", "Загрузка и проверка"))
                } currentValueLabel: { Text("\(percent)%").monospacedDigit() }
                .tint(.orange).padding(.horizontal, 24).padding(.bottom, 14)
            } else if !transfer.message.isEmpty {
                Text(transfer.message).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.bottom, 14)
            }
            Divider()
            HStack(spacing: 10) {
                if ready {
                    Button(text("Current app", "Текущая версия")) {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }.buttonStyle(.plain)
                } else if transfer.percent == nil {
                    Button(text("Skip Version", "Пропустить версию"), action: skip)
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Spacer()
                Button(text("Later", "Позже"), action: later).keyboardShortcut(.cancelAction)
                if transfer.percent != nil {
                    Button(text("Cancel download", "Отменить загрузку")) { transfer.cancel() }
                } else if ready {
                    Button(text("Show ZIP in Finder", "Показать ZIP в Finder")) { transfer.reveal() }
                        .buttonStyle(.borderedProminent).tint(.orange)
                } else if let size = release.package?.size {
                    Button(action: download) {
                        Text(text("Download", "Скачать") + " · " + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                    }.buttonStyle(.borderedProminent).tint(.orange)
                } else {
                    Link(text("View releases", "Открыть релизы"), destination: URL(string: "https://github.com/NESHTAT/zun/releases")!)
                }
            }.controlSize(.large).padding(.horizontal, 24).padding(.vertical, 16)
        }.frame(width: 510)
    }
}

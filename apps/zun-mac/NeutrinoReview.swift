import SwiftUI

struct NeutrinoReview: View {
    let draft: NeutrinoBundle.Draft
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Neutrino-2 · Mac").font(.title3.bold())
            Label(text("Base files verified", "Основные файлы проверены"), systemImage: "checkmark.circle")
            switch draft {
            case .verified:
                Label(text("Draft v4 verified", "Draft v4 проверен"), systemImage: "checkmark.circle")
            case .absent:
                Text(text("Standard mode without Draft v4.", "Обычный режим без Draft v4."))
            case .invalid:
                Label(text("Draft v4 failed verification. Only the base files are valid.",
                           "Draft v4 не прошёл проверку. Подтверждены только основные файлы."),
                      systemImage: "exclamationmark.triangle")
            }
            Text(text("Chat requires a compatible Fermion Metal runtime. It is not included in this build.",
                      "Для чата нужен совместимый движок Fermion Metal. В этой сборке его нет."))
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text(verbatim: "Powered by Neutrino, Fermion Research").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(text("Done", "Готово"), action: close).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 440).onExitCommand(perform: close)
    }
}

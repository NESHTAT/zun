import SwiftUI

struct NeutrinoReview: View {
    let draft: NeutrinoBundle.Draft
    let size: Int64
    let availability: FermionSession.Availability
    let canStart: Bool
    let start: () -> Void
    let close: () -> Void

    private var note: String {
        switch availability {
        case .unsupported:
            return text("This build requires macOS 27, Metal and at least 32 GiB of memory.",
                        "Для запуска нужны macOS 27, Metal и не менее 32 ГиБ памяти.")
        case .missing:
            return text("This build does not include Fermion Metal. Only file checks are available.",
                        "В этой сборке нет движка Fermion Metal. Доступна только проверка файлов.")
        case .unverified:
            return text("ZUN cannot verify this Fermion Metal build. Launch is unavailable.",
                        "ZUN не может подтвердить эту сборку Fermion Metal. Запуск недоступен.")
        case .available:
            return canStart
                ? text("ZUN will recheck the files and memory, then start a new chat. An idle ZUN workspace will stop.",
                       "ZUN повторно проверит файлы и память и откроет новый чат. Если движок ZUN простаивает, он остановится.")
                : text("Finish the current operation or save the unfinished reply, then check the folder again.",
                       "Завершите текущую операцию или сохраните неполный ответ и проверьте папку снова.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Neutrino-2 · Mac").font(.title3.bold())
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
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
            Text(note)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Text(verbatim: "Powered by Neutrino, Fermion Research").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                if availability == .available && canStart {
                    Button(text("Cancel", "Отмена"), action: close).keyboardShortcut(.cancelAction)
                    Button(text("Start", "Запустить"), action: start).keyboardShortcut(.defaultAction)
                } else {
                    Button(text("Done", "Готово"), action: close).keyboardShortcut(.defaultAction)
                }
            }
        }.padding(22).frame(width: 440).onExitCommand(perform: close)
    }
}

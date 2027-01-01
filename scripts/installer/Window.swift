import SwiftUI

private func ease(_ t: Double, _ start: Double, _ duration: Double) -> Double {
    let x = min(1, max(0, (t - start) / duration))
    return x * x * (3 - 2 * x)
}

private struct Artwork {
    let onyx = NSImage(named: "onyx")!
    let satin = NSImage(named: "mark")!
}

private struct Brand: View {
    let art: Artwork
    let dark: Bool
    let reduced: Bool
    let intro: Double
    private var ink: Color { Color(white: dark ? 0.97 : 0.08) }

    var body: some View {
        let t = reduced ? 2 : intro
        let reveal = ease(t, 0.26, 0.65)
        let enter = ease(t, -0.12, 0.68)
        let shine = ease(t, 0.38, 0.84)
        let fox = Image(nsImage: dark ? art.satin : art.onyx).resizable().scaledToFit()
            .frame(width: 92, height: 92)
        return ZStack {
            Text("ZUN").font(.system(size: 62, weight: .bold)).tracking(-2)
                .foregroundStyle(ink)
                .mask(alignment: .leading) { Rectangle().frame(width: 148 * reveal) }
                .offset(x: 114 - 58 * reveal)
                .opacity(reveal)
            fox.overlay {
                LinearGradient(colors: [.clear, .white.opacity(0.56), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 42, height: 150).rotationEffect(.degrees(18))
                    .offset(x: 190 * shine - 95).mask(fox)
            }
            .scaleEffect(0.88 + 0.12 * enter)
            .opacity(0.28 + 0.72 * enter)
            .offset(x: -78 * reveal)
        }.accessibilityElement(children: .ignore).accessibilityLabel("ZUN")
    }

}

@MainActor private final class Controller: NSObject, ObservableObject, NSApplicationDelegate, NSWindowDelegate {
    let installer = Install.current
    private var expected: Install.Version?
    private var window: NSWindow!
    @Published var busy = false
    @Published var opening = false
    @Published var done = false
    @Published var blocked = false
    @Published var progress = 0.0
    @Published var status = ""
    var title: String { blocked ? "Закрыть" : done ? "Открыть ZUN" : expected == nil ? "Установить" : "Обновить" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            expected = try installer.inspect()
            done = expected?.tag == Payload.tag && expected?.build == Payload.build
            let prefix = done ? "Уже установлено" : expected.map { "Сейчас №\($0.build)" } ?? "Программы пользователя"
            status = "\(prefix)  ·  \(Payload.tag.dropFirst()) №\(Payload.build)"
        } catch { blocked = true; status = error.localizedDescription }
        window = NSWindow(contentViewController: NSHostingController(rootView: InstallerView(model: self)))
        window.title = "Установка ZUN"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !busy }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        busy ? .terminateCancel : .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func act() {
        guard !busy, !opening else { return }
        if blocked { window.close(); return }
        if done {
            opening = true
            status = "Проверка подписи"
            Task {
                defer { opening = false }
                do {
                    try await Task.detached(priority: .userInitiated) { [installer] in
                        try installer.verifyInstalled()
                    }.value
                } catch {
                    status = error.localizedDescription
                    return
                }
                guard window.isVisible else { return }
                status = "Открытие ZUN"
                do {
                    _ = try await NSWorkspace.shared.openApplication(at: installer.app, configuration: .init())
                    window.close()
                } catch {
                    status = "Не удалось открыть ZUN. Проверьте папку «Программы»."
                }
            }
            return
        }
        busy = true
        window.standardWindowButton(.closeButton)?.isEnabled = false
        let operation = installer, previous = expected
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try operation.install(expected: previous) { fraction, message in
                    DispatchQueue.main.async { self.progress = fraction; self.status = message }
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                self.window.standardWindowButton(.closeButton)?.isEnabled = true
                switch result {
                case .success:
                    self.done = true
                    self.status = "ZUN установлен  ·  Сборка №\(Payload.build)"
                case .failure(let error):
                    self.progress = 0
                    self.status = error.localizedDescription
                }
            }
        }
    }
}

private struct InstallerView: View {
    @ObservedObject var model: Controller
    @Environment(\.accessibilityReduceMotion) var reduce
    @Environment(\.colorScheme) var scheme
    @State private var start = Date()
    @State private var resting = false
    private let art = Artwork()
    private var dark: Bool { scheme == .dark }
    private var ink: Color { Color(white: dark ? 0.97 : 0.08) }
    private var paper: Color { Color(white: dark ? 0.055 : 0.99) }

    private var control: some View {
        Button(action: model.act) {
            ZStack {
                Capsule().fill(ink.opacity(model.busy ? 0.32 : 1))
                    .frame(width: model.busy ? 238 : 176, height: model.busy ? 4 : 46)
                Capsule().fill(ink).frame(width: 238 * model.progress, height: 4)
                    .frame(width: 238, alignment: .leading).opacity(model.busy ? 1 : 0)
                    .animation(reduce ? nil : .easeOut(duration: 0.1), value: model.busy)
                HStack(spacing: 8) {
                    if model.done { Image(systemName: "checkmark.circle.fill") }
                    Text(model.title)
                }
                .foregroundStyle(paper)
                .transaction { $0.animation = nil }
                .opacity(model.busy ? 0 : 1)
                .animation(reduce ? nil : .easeOut(duration: 0.1).delay(model.busy ? 0 : 0.15), value: model.busy)
            }
            .font(.system(size: 16, weight: .semibold))
            .frame(width: 244, height: 52).contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.defaultAction)
        .disabled(model.busy || model.opening)
        .animation(reduce ? nil : .easeInOut(duration: 0.25), value: model.busy)
        .animation(reduce ? nil : .easeOut(duration: 0.18), value: model.progress)
        .accessibilityLabel(model.busy || model.opening ? model.status : model.title)
        .accessibilityValue(model.busy ? "\(Int(model.progress * 100)) %" : "")
    }

    var body: some View {
        ZStack {
            paper
            RadialGradient(colors: [ink.opacity(dark ? 0.072 : 0.035), .clear],
                           center: UnitPoint(x: 0.5, y: 0.38), startRadius: 0, endRadius: 260)
            TimelineView(.animation(minimumInterval: 1 / 60, paused: resting || reduce)) { timeline in
                Brand(art: art, dark: dark, reduced: reduce || resting,
                      intro: timeline.date.timeIntervalSince(start))
            }.offset(y: -44)
                .task {
                    try? await Task.sleep(for: .seconds(1.3))
                    resting = true
                }
            control.offset(y: 76)
            Text(model.status).multilineTextAlignment(.center).frame(width: 510)
                .font(.system(size: 13)).foregroundStyle(ink.opacity(0.74)).offset(y: 143)
        }.frame(width: 600, height: 380)
    }
}

@main private struct Installer {
    @MainActor static func main() {
        let app = NSApplication.shared
        let controller = Controller()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}

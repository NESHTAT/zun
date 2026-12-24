import SwiftUI
import AVFoundation
import Speech

@MainActor
final class ChatDictation: ObservableObject {
    enum Phase { case idle, requesting, listening, finishing, review }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var transcript = ""
    @Published private(set) var levels = Array(repeating: CGFloat(0), count: 60)
    @Published var error = ""
    private(set) var permissionSettings: URL?
    var active: Bool { phase != .idle }
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var revision = UUID()
    private var accept: ((String) -> Void)?

    func start(_ apply: @escaping (String) -> Void) {
        guard !active else { return }
        error = ""
        phase = .requesting
        let id = revision
        accept = apply
        Task { [self] in
            guard let speech = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")),
                  speech.supportsOnDeviceRecognition else {
                fail("Включите русскую диктовку в настройках клавиатуры macOS.")
                return
            }
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard id == revision else { return }
            guard allowed else {
                fail("Разрешите ZUN доступ к микрофону.")
                permissionSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                return
            }
            let status = await withCheckedContinuation { result in
                SFSpeechRecognizer.requestAuthorization { result.resume(returning: $0) }
            }
            guard id == revision else { return }
            guard status == .authorized else {
                fail("Разрешите ZUN распознавание речи.")
                permissionSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
                return
            }
            guard speech.isAvailable else { fail("Локальная диктовка временно недоступна."); return }
            recognizer = speech
            let audio = AVAudioEngine()
            let input = audio.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { fail("Подключите микрофон."); return }
            let stream = SFSpeechAudioBufferRecognitionRequest()
            stream.requiresOnDeviceRecognition = true
            stream.shouldReportPartialResults = true
            stream.addsPunctuation = true
            request = stream
            engine = audio
            input.installTap(onBus: 0, bufferSize: 2048, format: format, block: Self.tap(stream) { [weak self] level in
                Task { @MainActor in
                    guard let self, self.revision == id, self.phase == .listening else { return }
                    self.levels = Array(self.levels.dropFirst()) + [level]
                }
            })
            do { try audio.start() }
            catch { fail("Не удалось включить микрофон."); return }
            phase = .listening
            task = speech.recognitionTask(with: stream) { [weak self] result, failure in
                let value = result?.bestTranscription.formattedString
                let done = result?.isFinal == true || failure != nil
                Task { @MainActor in
                    guard let self, self.revision == id, self.phase != .review else { return }
                    if let value, !value.isEmpty { self.transcript = value }
                    if done { self.finish() }
                }
            }
        }
    }

    // Audio callbacks run on a realtime thread, outside the UI actor.
    private nonisolated static func tap(_ request: SFSpeechAudioBufferRecognitionRequest,
                                        level: @escaping @Sendable (CGFloat) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            request.append(buffer)
            guard let samples = buffer.floatChannelData?[0] else { return }
            var peak: Float = 0
            for i in stride(from: 0, to: Int(buffer.frameLength), by: 4) { peak = max(peak, abs(samples[i])) }
            level(CGFloat(min(1, sqrt(peak) * 2)))
        }
    }

    private func stopAudio() {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        request?.endAudio()
        request = nil
    }
    func confirm() {
        if phase == .review { insert(); return }
        guard phase == .listening else { return }
        phase = .finishing
        stopAudio()
        let id = revision
        Task {
            try? await Task.sleep(for: .seconds(2))
            if revision == id && phase == .finishing { finish() }
        }
    }
    private func finish() {
        guard !transcript.isEmpty else { fail("Не удалось распознать речь. Попробуйте ещё раз."); return }
        if phase == .finishing { insert() }
        else { stopAudio(); phase = .review }
    }
    private func insert() {
        let value = transcript, callback = accept
        cancel()
        callback?(value)
    }
    private func fail(_ message: String) { cancel(); error = message }
    func cancel() {
        error = ""
        permissionSettings = nil
        revision = UUID()
        stopAudio()
        task?.cancel()
        task = nil
        recognizer = nil
        accept = nil
        transcript = ""
        phase = .idle
        levels = Array(repeating: 0, count: 60)
    }
    #if ZUN_WORKSPACE_TEST
    func simulate(_ value: String, apply: @escaping (String) -> Void) {
        phase = .review
        transcript = value
        accept = apply
    }
    #endif
}

struct DictationBar: View {
    @ObservedObject var voice: ChatDictation
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        HStack(spacing: 12) {
            Button { voice.cancel() } label: {
                ChatGlyph(.cancel).frame(width: 38, height: 38).contentShape(Circle())
            }.buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("Отменить диктовку")
            if voice.phase == .requesting || voice.phase == .finishing {
                ProgressView().controlSize(.small)
                Text(voice.phase == .requesting ? "Подключаю микрофон…" : "Распознаю…")
                    .font(.chat(14)).foregroundStyle(.secondary)
                Spacer()
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    if !reduced && voice.phase == .listening {
                        Canvas { context, size in
                            let step = size.width / CGFloat(voice.levels.count)
                            for (i, level) in voice.levels.enumerated() {
                                let h = 2 + level * (size.height - 2)
                                let rect = CGRect(x: CGFloat(i)*step, y: (size.height-h)/2, width: min(3, step*0.7), height: h)
                                context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(.primary.opacity(0.35 + Double(level)*0.6)))
                            }
                        }.frame(height: 17).accessibilityHidden(true)
                    }
                    Text(voice.transcript.isEmpty ? "Слушаю…" : voice.transcript)
                        .font(.chat(14)).lineLimit(1).truncationMode(.head)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Button { voice.confirm() } label: {
                ChatGlyph(.confirm)
                    .frame(width: 38, height: 38).foregroundStyle(.white).background(Color(red: 1, green: 0.35, blue: 0), in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("Вставить в черновик")
                .disabled(voice.phase != .listening && voice.phase != .review)
        }
    }
}

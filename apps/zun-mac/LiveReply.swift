import SwiftUI
import QuartzCore

extension ContinuousClock.Instant {
    func seconds(since start: Self) -> Double {
        let elapsed = (self - start).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }
}

// Only the active answer observes the frame clock. Completed turns are plain text.
@MainActor
final class LiveReply: NSObject, ObservableObject {
    // Keep disclosure state attached to the same turn after it enters history.
    private(set) var messageID = UUID()
    @Published private(set) var frame = AttributedString() {
        didSet {
            guard firstTextAt == nil, frame.characters.contains(where: { !$0.isWhitespace }) else { return }
            firstTextAt = .now
        }
    }
    private var started = ContinuousClock.now
    private(set) var firstTextAt: ContinuousClock.Instant?
    var firstTextSeconds: Double? { firstTextAt?.seconds(since: started) }
    var elapsedSeconds: Double { ContinuousClock.now.seconds(since: started) }
    @Published var reasoning = ""
    private(set) var received = ""
    // The animation can lag behind the received stream at completion.
    var hasAnswerText: Bool { received.contains { !$0.isWhitespace } }
    private(set) var visible = ""
    // The transport can be ahead of the display link, including on a hidden window.
    var interruptedText: String { hasAnswerText ? received : "" }
    private var queue = ""
    private var ticker: CADisplayLink?
    private var revision = 0
    private var finishing = false
    private struct Word {
        var text: String
        let born: ContinuousClock.Instant
    }
    private var tail: [Word] = []
    private var solid = ""

    func reset() {
        stop()
        messageID = UUID()
        started = .now
        firstTextAt = nil
        frame = AttributedString()
        visible = ""
        received = ""
        solid = ""
        finishing = false
        reasoning = ""
    }

    func stop() {
        revision += 1
        ticker?.invalidate()
        ticker = nil
        tail.removeAll()
        queue = ""
    }

    func append(_ delta: String) {
        guard !delta.isEmpty else { return }
        received += delta
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let screen = NSScreen.main else {
            stop()
            visible = received
            solid = received
            frame = AttributedString(received)
            return
        }
        queue += delta
        guard ticker == nil else { return }
        advance()
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        ticker = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard link === ticker else { return }
        advance()
        if queue.isEmpty && tail.isEmpty {
            link.invalidate()
            ticker = nil
        }
    }

    private func advance() {
        let now = ContinuousClock.now
        if !queue.isEmpty {
            // After a burst or a suspended window, animate only the trailing
            // text. Avoid rescanning and shifting a large Unicode string per frame.
            if queue.utf8.count > 512 || queue.count > 96 {
                let split = queue.index(queue.endIndex, offsetBy: -24, limitedBy: queue.startIndex) ?? queue.endIndex
                visible += queue[..<split]
                solid = visible
                tail.removeAll(keepingCapacity: true)
                queue = String(queue[split...])
            }
            let count = queue.count
            let pace = finishing ? max(4, (count + 2) / 3) : max(1, (count + 7) / 8)
            let end = queue.index(queue.startIndex, offsetBy: min(count, pace))
            let piece = String(queue[..<end])
            queue.removeSubrange(..<end)
            visible += piece
            for character in piece {
                if tail.isEmpty {
                    if character.isWhitespace || solid.last?.isWhitespace == false {
                        solid.append(character)
                        continue
                    }
                    tail.append(Word(text: "", born: now))
                } else if !character.isWhitespace && tail.last?.text.last?.isWhitespace == true {
                    tail.append(Word(text: "", born: now))
                }
                tail[tail.count - 1].text.append(character)
            }
        }
        while let first = tail.first, tail.count > 4 || now - first.born >= .milliseconds(180) {
            solid += tail.removeFirst().text
        }
        var result = AttributedString(solid)
        for (index, part) in tail.enumerated() {
            let progress = min(1, now.seconds(since: part.born) / 0.18)
            let eased = 1 - (1 - progress) * (1 - progress)
            let distance = Double(tail.count - index - 1) / 4
            var fresh = AttributedString(part.text)
            fresh.foregroundColor = Color.primary.opacity(0.4 + 0.6 * max(distance, eased))
            result += fresh
        }
        frame = result
    }

    func finish() async {
        finishing = true
        let version = revision
        // Bound catch-up even for a server that sends a single large chunk.
        for _ in 0..<12 where !queue.isEmpty && version == revision {
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
        guard version == revision else { return }
        stop()
        visible = received
        frame = AttributedString(visible)
    }
}

struct ReasoningView: View {
    let content: String
    let active: Bool
    @Binding var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if !content.isEmpty {
            let label = active ? text("Thinking…", "Размышляю…") : text("Reasoning", "Размышления")
            VStack(alignment: .leading, spacing: 5) {
                Button {
                    withAnimation(reduced ? nil : .easeOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "lightbulb").font(.system(size: 14))
                            .symbolEffect(.pulse, options: .repeating, isActive: active && !reduced)
                        Text(label).font(.chat(13, weight: .medium))
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }.frame(minHeight: 30).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .accessibilityValue(expanded ? text("Expanded", "Развёрнуто") : text("Collapsed", "Свёрнуто"))
                if expanded {
                    Text(verbatim: content).textSelection(.enabled).font(.chat(14)).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 21).padding(.bottom, 8)
                        .transition(reduced ? .identity : .opacity)
                }
            }.foregroundStyle(Color(white: scheme == .dark ? 0.71 : 0.36))
        }
    }
}

struct LiveReplyView: View {
    @ObservedObject var reply: LiveReply
    var compact = false
    var expansion: Binding<UUID?>?
    @ViewState private var compactExpansion: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let selection = expansion ?? $compactExpansion
        let id = reply.messageID
        ReasoningView(content: reply.reasoning, active: reply.frame.characters.isEmpty,
                      expanded: Binding(get: { selection.wrappedValue == id },
                                        set: { selection.wrappedValue = $0 ? id : nil }))
        if reply.frame.characters.isEmpty && reply.reasoning.isEmpty {
            let label = Text(text("Preparing an answer…", "Готовлю ответ…")).font(.chat(15))
            label.foregroundStyle(.secondary).overlay {
                if !reduced {
                    GeometryReader { area in
                        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                            let phase = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.5) / 1.5
                            LinearGradient(colors: [.clear, .primary.opacity(0.82), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: area.size.width * 0.5)
                                .offset(x: area.size.width * (1.5 * phase - 0.5))
                        }
                    }.mask(label).accessibilityHidden(true)
                }
            }
        } else if !reply.frame.characters.isEmpty {
            Group {
                if compact {
                    Text(reply.frame)
                } else {
                    ChatMarkup(source: reply.visible, streaming: !reduced).equatable()
                }
            }.font(.chat(16)).lineSpacing(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transaction { if compact || reduced { $0.animation = nil } }
        }
    }
}

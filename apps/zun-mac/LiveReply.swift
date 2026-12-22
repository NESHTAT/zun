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
    @Published private(set) var frame = AttributedString() {
        didSet {
            guard firstTextAt == nil, frame.characters.contains(where: { !$0.isWhitespace }) else { return }
            firstTextAt = .now
        }
    }
    private var started = ContinuousClock.now
    private(set) var firstTextAt: ContinuousClock.Instant?
    var firstTextSeconds: Double? { firstTextAt?.seconds(since: started) }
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
    private var tail: [(text: String, time: ContinuousClock.Instant)] = []
    private var solid = ""

    func reset() {
        stop()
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
            let count = queue.count
            let pace = finishing ? max(4, (count + 2) / 3) : min(24, 1 + count / 16)
            let end = queue.index(queue.startIndex, offsetBy: min(count, pace))
            let piece = String(queue[..<end])
            queue.removeSubrange(..<end)
            visible += piece
            tail.append((piece, now))
        }
        while let first = tail.first, now - first.time >= .milliseconds(144) {
            solid += tail.removeFirst().text
        }
        var result = AttributedString(solid)
        for part in tail {
            let elapsed = (now - part.time).components
            let progress = min(1, Double(elapsed.attoseconds) / 1.44e17)
            var fresh = AttributedString(part.text)
            fresh.foregroundColor = Color.primary.opacity(1 - 0.62 * pow(1 - progress, 2))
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

    var body: some View {
        if !content.isEmpty {
            DisclosureGroup(active ? text("Thinking…", "Размышляю…") : text("Reasoning", "Размышления")) {
                Text(verbatim: content).textSelection(.enabled).lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12).overlay(alignment: .leading) { Divider() }
                    .padding(.vertical, 6)
            }.foregroundStyle(.secondary).font(.callout)
        }
    }
}

struct LiveReplyView: View {
    @ObservedObject var reply: LiveReply
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        ReasoningView(content: reply.reasoning, active: reply.frame.characters.isEmpty)
        if reply.frame.characters.isEmpty && reply.reasoning.isEmpty {
            HStack(spacing: 10) {
                if !reduced {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                        let time = tick.date.timeIntervalSinceReferenceDate
                        HStack(spacing: 4) {
                            ForEach(0..<3, id: \.self) { i in
                                let wave = (sin(time * 5 - Double(i) * 0.95) + 1) / 2
                                Circle().fill(.orange).frame(width: 5, height: 5)
                                    .offset(y: 2 - 4 * wave).opacity(0.35 + wave * 0.65)
                            }
                        }
                    }.frame(width: 24, height: 18)
                }
                Text(text("Preparing an answer…", "Готовлю ответ…"))
                    .foregroundStyle(.secondary)
            }
        } else if !reply.frame.characters.isEmpty {
            Text(reply.frame).font(.system(size: 15)).lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transaction { $0.animation = nil }
        }
    }
}

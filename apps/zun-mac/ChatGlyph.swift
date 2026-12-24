import SwiftUI

// NSHT_web composer: 24-unit viewBox, rounded 1.7-unit strokes.
struct ChatGlyph: View {
    enum Kind { case plus, mic, globe, gauge, send, stop, cancel, confirm }
    let kind: Kind
    init(_ kind: Kind) { self.kind = kind }

    var body: some View {
        Group {
            if kind == .stop {
                RoundedRectangle(cornerRadius: 3).frame(width: 13, height: 13)
            } else {
                path.stroke(style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
            }
        }.frame(width: 24, height: 24).accessibilityHidden(true)
    }

    private var path: Path {
        var p = Path()
        func line(_ x: CGFloat, _ y: CGFloat, _ a: CGFloat, _ b: CGFloat) {
            p.move(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: a, y: b))
        }
        switch kind {
        case .plus:
            line(4, 12, 20, 12)
            line(12, 4, 12, 20)
        case .mic:
            p.addRoundedRect(in: CGRect(x: 8, y: 2, width: 8, height: 13), cornerSize: CGSize(width: 4, height: 4))
            line(5, 11.5, 5, 12.5)
            p.addArc(center: CGPoint(x: 12, y: 12.5), radius: 7, startAngle: .degrees(180), endAngle: .zero, clockwise: true)
            p.addLine(to: CGPoint(x: 19, y: 11.5))
            line(12, 19.5, 12, 22)
        case .globe:
            p.addEllipse(in: CGRect(x: 3.5, y: 3.5, width: 17, height: 17))
            line(3.5, 12, 20.5, 12)
            for x: CGFloat in [8.35, 15.65] {
                p.move(to: CGPoint(x: 12, y: 3.5))
                p.addQuadCurve(to: CGPoint(x: x, y: 12), control: CGPoint(x: x, y: 6.8))
                p.addQuadCurve(to: CGPoint(x: 12, y: 20.5), control: CGPoint(x: x, y: 17.2))
            }
        case .gauge:
            p.addArc(center: CGPoint(x: 12, y: 13), radius: 9, startAngle: .degrees(150), endAngle: .degrees(390), clockwise: false)
            p.closeSubpath()
            line(12, 14, 16, 9)
        case .send:
            line(12, 20, 12, 4)
            line(5, 11, 12, 4)
            p.addLine(to: CGPoint(x: 19, y: 11))
        case .cancel:
            line(5, 5, 19, 19)
            line(5, 19, 19, 5)
        case .confirm:
            line(4, 12, 10, 18)
            p.addLine(to: CGPoint(x: 20, y: 6))
        case .stop: break
        }
        return p
    }
}

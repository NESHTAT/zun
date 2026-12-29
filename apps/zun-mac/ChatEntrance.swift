import SwiftUI

struct FoxDestination: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

// Keep the SVG's gradients, layer order and coordinate system intact.
private enum FoxLayers {
    static let satin = load("mark")
    static let onyx = load("onyx")

    private static func load(_ name: String) -> [NSImage] {
        guard let url = Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "Web"),
              let data = try? Data(contentsOf: url) else { return [] }
        let groups = [["leftEar", "rightEar"], ["back", "cross"], ["cheekL", "cheekR"], ["front"]]
        return groups.compactMap { names in
            guard let doc = try? XMLDocument(data: data), let root = doc.rootElement() else { return nil }
            let paths = root.elements(forName: "path")
            for path in paths where !names.contains(where: { path.attribute(forName: "fill")?.stringValue == "url(#\($0))" }) {
                path.detach()
            }
            guard root.elements(forName: "path").count == names.count else { return nil }
            return NSImage(data: doc.xmlData)
        }
    }
}

struct ChatEntrance: View {
    static let duration = 1.45
    let start: Date?
    let destination: CGRect?
    @Environment(\.colorScheme) private var scheme

    private func ease(_ time: Double, _ from: Double, _ to: Double) -> Double {
        let x = min(1, max(0, (time - from) / (to - from)))
        return x * x * (3 - 2 * x)
    }

    var body: some View {
        GeometryReader { area in
            TimelineView(.animation(paused: start == nil)) { clock in
                let t = start.map { max(0, clock.date.timeIntervalSince($0)) } ?? 0
                let travel = ease(t, 0.80, 1.23)
                let reveal = ease(t, 1.12, Self.duration)
                let title = ease(t, 0.42, 0.69) * (1 - ease(t, 0.82, 1.07))
                let cx = area.size.width / 2
                let cy = area.size.height / 2 - 22
                let target = destination ?? CGRect(x: cx - 52, y: cy - 52, width: 104, height: 104)
                let size = 104 + (target.width - 104) * travel
                ZStack {
                    (scheme == .dark ? Color.black : Color.white).opacity(1 - reveal)
                    artwork(t)
                        .frame(width: size, height: size)
                        .opacity(destination == nil ? 1 - ease(t, 0.88, 1.12) : 1)
                        .position(x: cx + (target.midX - cx) * travel, y: cy + (target.midY - cy) * travel)
                    Text(verbatim: "ZUN").font(.chat(24, weight: .semibold)).tracking(3)
                        .foregroundStyle(scheme == .dark ? Color.white : Color.black)
                        .opacity(title).position(x: cx, y: cy + 76 + 6 * (1 - title))
                }
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func artwork(_ t: Double) -> some View {
        let layers = scheme == .dark ? FoxLayers.satin : FoxLayers.onyx
        if layers.count == 4 && t < 0.74 {
            ZStack {
                ForEach(layers.indices, id: \.self) { i in
                    let start = [0.0, 0.04, 0.17, 0.12][i]
                    let p = ease(t, start, start + [0.36, 0.47, 0.41, 0.55][i])
                    let direction: CGFloat = i == 1 ? -1 : 1
                    Image(nsImage: layers[i]).resizable().scaledToFit()
                        .mask {
                            if i == 1 || i == 3 {
                                LinearGradient(colors: [.white, .white, .clear],
                                               startPoint: UnitPoint(x: 1.5 * p - 0.5, y: 0.5),
                                               endPoint: UnitPoint(x: 1.5 * p, y: 0.5))
                                    .scaleEffect(x: -direction, y: 1)
                            } else { Color.white }
                        }
                        .offset(x: i == 1 || i == 3 ? direction * 13 * (1 - p) : 0,
                                y: (i == 0 ? -9 : 8) * (1 - p))
                        .opacity(min(1, p * 2))
                }
            }
        } else {
            RibbonFox().opacity(ease(t, 0, 0.5))
        }
    }
}

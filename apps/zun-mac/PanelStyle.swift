import SwiftUI

// Draw at the destination scale, including the small status item on Retina displays.
enum PanelStyle {
    static let surface = Color(white: 0.065)
    static let muted = Color(white: 0.68)
    static let raised = Color(white: 0.155)

    @MainActor static func foxImage(_ color: NSColor) -> NSImage {
        let source = fox.copy() as! NSImage
        source.isTemplate = false
        return NSImage(size: source.size, flipped: false) { rect in
            source.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}

struct PanelFox: View {
    var body: some View {
        Image(nsImage: MenuFox.offline).resizable().frame(width: 26, height: 26)
            .accessibilityHidden(true)
    }
}

struct PanelButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let active = enabled && (hovered || configuration.isPressed)
        return configuration.label
            .font(.chat(13, weight: .medium))
            .foregroundStyle(primary ? Color.black : active ? .white : PanelStyle.muted)
            .background(primary ? Color(white: active ? 0.85 : 0.97) : active ? PanelStyle.raised : .clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = $0 }
    }
}

extension View {
    func menuSurface() -> some View {
        padding(14).frame(width: 304).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.white).background(PanelStyle.surface)
            .tint(.white).environment(\.colorScheme, .dark)
    }
}

import CreatorMicroMonitor
import SwiftUI

extension BindingLight.Effect {
    var title: String {
        switch self {
        case .off: "Off"
        case .solid: "Solid"
        case .breathe: "Breathe"
        case .pulse: "Soft pulse"
        case .rainbow: "Rainbow"
        }
    }
}

extension BindingLight {
    var pattern: LightPattern? {
        let style: LightPattern.Style
        switch effect {
        case .off: return nil
        case .solid: style = .effect(.solid)
        case .breathe: style = .effect(.breath)
        case .pulse: style = .softPulse
        case .rainbow: style = .effect(.rainbow)
        }
        return LightPattern(style: style, rgb: color, brightness: brightness, speed: speed)
    }

    var tint: Color { SavedLightEmission(rgb: color, strength: 1).color }

    @MainActor
    static func rgb(_ color: Color) -> UInt32? {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent)
    }
}

struct BindingLightFields: View {
    @Binding var light: BindingLight

    private var color: Binding<Color> {
        Binding(get: { light.tint }, set: { value in
            if let rgb = BindingLight.rgb(value) { light.color = rgb }
        })
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 13) {
            GridRow {
                Text("Effect")
                Picker("Effect", selection: $light.effect) {
                    ForEach(BindingLight.Effect.allCases, id: \.self) { value in
                        Text(value.title).tag(value)
                    }
                }.labelsHidden().accessibilityLabel("Key effect").frame(maxWidth: .infinity, alignment: .leading)
                    .gridCellColumns(2)
            }
            if light.effect != .off {
                if light.effect != .rainbow {
                    GridRow {
                        Text("Color")
                        HStack {
                            ColorPicker("Key color", selection: color, supportsOpacity: false)
                                .labelsHidden().accessibilityLabel("Key color")
                            Text(light.hex).font(.body.monospaced()).textSelection(.enabled)
                        }.gridCellColumns(2)
                    }
                }
                slider("Brightness", $light.brightness)
                if light.effect.animated { slider("Speed", $light.speed) }
            }
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>) -> some View {
        GridRow {
            Text(title)
            Slider(value: Binding(get: { value.wrappedValue }, set: {
                value.wrappedValue = ($0 * 100).rounded() / 100
            }), in: 0...1).accessibilityLabel(title).frame(maxWidth: .infinity)
            Text(value.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit().frame(width: 43, alignment: .trailing)
        }
    }
}

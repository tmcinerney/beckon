import CreatorMicroMonitor
import SwiftUI

/// A display model. The device provides presets, not animation frames or timing curves.
struct LightPattern: Equatable {
    enum Style: Hashable {
        case effect(PadLightingEffect.Mode)
        case softPulse

        var name: String {
            switch self {
            case .effect(let mode): return mode.rawValue.capitalized
            case .softPulse: return "Soft pulse"
            }
        }

        var moves: Bool {
            switch self {
            case .effect(.solid), .effect(.gradient): return false
            case .effect(.rainbow), .effect(.snake), .effect(.breath), .softPulse: return true
            }
        }
    }

    let style: Style
    let rgb: UInt32
    let brightness: Double
    let speed: Double

    init?(style: Style, rgb: UInt32, brightness: Double, speed: Double) {
        guard (0...1).contains(brightness), brightness > 0, rgb != 0 || style == .effect(.rainbow) else { return nil }
        self.style = style
        self.rgb = rgb
        self.brightness = brightness
        self.speed = (0...1).contains(speed) ? speed : 0.5
    }

    var period: TimeInterval {
        let slowest: TimeInterval = switch style {
        case .effect(.rainbow): 16
        case .effect(.snake): 10
        case .softPulse: 5
        default: 9
        }
        return slowest * pow(0.25, speed)
    }

    /// A turn starts on the right and runs clockwise. Wrapping keeps the seam invisible.
    func sample(at turn: Double, elapsed: TimeInterval) -> Color {
        let phase = (elapsed / period).truncatingRemainder(dividingBy: 1)
        let level: Double
        switch style {
        case .effect(.solid): level = 1
        case .effect(.breath): level = 0.55 + 0.45 * cos(2 * .pi * phase)
        case .softPulse: level = 0.78 + 0.22 * cos(2 * .pi * phase)
        case .effect(.gradient): level = 0.64 + 0.36 * cos(2 * .pi * (turn + 0.125))
        case .effect(.snake):
            let distance = phase - turn
            let tail = distance - floor(distance)
            // Fade the leading edge too, so a cap never jumps from off to full brightness.
            level = max(0, 1 - tail / 0.48) * min(1, tail / 0.06)
        case .effect(.rainbow):
            let hue = turn - phase
            return Color(hue: hue - floor(hue), saturation: 0.83, brightness: 1).opacity(brightness)
        }
        return SavedLightEmission(rgb: rgb, strength: brightness * level).color
    }

    /// A single sampled gradient lights both the inner diffuser and the case halo.
    func ring(at elapsed: TimeInterval) -> AngularGradient {
        let count = switch style {
        case .effect(.snake): 48
        case .effect(.rainbow), .effect(.gradient): 24
        default: 1
        }
        let colors = (0...count).map { sample(at: Double($0) / Double(count), elapsed: elapsed) }
        return AngularGradient(colors: colors, center: .center)
    }
}

extension PadLightingZone {
    var pattern: LightPattern? {
        guard case .effect(let effect) = self else { return nil }
        return LightPattern(style: .effect(effect.mode), rgb: effect.color,
                            brightness: effect.brightness, speed: effect.speed ?? 0.5)
    }
}

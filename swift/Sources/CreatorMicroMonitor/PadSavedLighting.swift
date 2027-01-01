package struct PadLightingEffect: Equatable, Sendable {
    package enum Mode: String, Sendable {
        case solid, rainbow, breath, gradient, snake
    }

    package let mode: Mode
    /// The saved preset's packed RGB color. Animated modes may emit other colors.
    package let color: UInt32
    package let brightness: Double
    package let speed: Double?
    package let magic: Double?
}

package enum PadLightingZone: Equatable, Sendable {
    case unknown
    case off
    case effect(PadLightingEffect)
}

/// Input stores presets for both zones. A key inherits the saved backlight
/// preset, but a host may be displaying a live override that isn't in the cache.
package struct PadSavedLighting: Equatable, Sendable {
    package let backlight: PadLightingZone
    package let underglow: PadLightingZone

    static let unknown = Self(backlight: .unknown, underglow: .unknown)
}

extension PadSavedLighting: Decodable {
    private enum Field: String, CodingKey { case backlight, underglow }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        backlight = (try? fields.decode(PadLightingZone.self, forKey: .backlight)) ?? .unknown
        underglow = (try? fields.decode(PadLightingZone.self, forKey: .underglow)) ?? .unknown
    }
}

extension PadLightingZone: Decodable {
    private enum Field: String, CodingKey { case effect, color, brightness, speed, magic }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let effect = try fields.decode(String.self, forKey: .effect)
        if effect == "off" {
            self = .off
            return
        }
        func fraction(_ key: Field) -> Double? {
            guard let value = try? fields.decode(Double.self, forKey: key), (0...1).contains(value) else { return nil }
            return value
        }
        guard let mode = PadLightingEffect.Mode(rawValue: effect),
              let color = try? fields.decode(UInt32.self, forKey: .color), color <= 0xff_ffff,
              let brightness = fraction(.brightness) else {
            self = .unknown
            return
        }
        self = .effect(PadLightingEffect(mode: mode, color: color, brightness: brightness,
                                        speed: fraction(.speed), magic: fraction(.magic)))
    }
}

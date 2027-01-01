import BeckonActions
import Foundation

/// The firmware runs one effect until the host restores the saved layer light.
package struct BindingLight: Equatable, Codable, Sendable {
    package enum Effect: String, CaseIterable, Codable, Sendable {
        case off, solid, breathe, pulse, rainbow

        var wireValue: Int {
            switch self {
            case .off: 0
            case .solid: 1
            case .rainbow: 3
            case .breathe: 4
            case .pulse: 6
            }
        }

        package var animated: Bool { self != .off && self != .solid }
    }

    package enum Event: String, CaseIterable, Sendable {
        case press, working, waiting, done, failed, idle
    }

    package var color: UInt32
    package var effect: Effect
    package var brightness: Double
    package var speed: Double

    package init(color: UInt32, effect: Effect = .solid, brightness: Double = 1, speed: Double = 0.5) {
        self.color = color
        self.effect = effect
        self.brightness = brightness
        self.speed = speed
    }

    package var hex: String { String(format: "#%06X", color) }

    var valid: Bool { color <= 0xff_ffff && (0...1).contains(brightness) && (0...1).contains(speed) }

    enum Field: String, CodingKey, CaseIterable { case color, effect, brightness, speed }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let value = try fields.decode(String.self, forKey: .color)
        guard value.wholeMatch(of: /#[0-9a-fA-F]{6}/) != nil, let color = UInt32(value.dropFirst(), radix: 16)
        else { throw PadPreferenceStore.Problem.invalid("Use #RRGGBB for each key color.") }
        try self.init(color: color, effect: fields.decode(Effect.self, forKey: .effect),
                      brightness: fields.decode(Double.self, forKey: .brightness),
                      speed: fields.decode(Double.self, forKey: .speed))
        guard valid else { throw PadPreferenceStore.Problem.invalid("Key brightness and speed must be between 0 and 1.") }
    }

    package func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode(hex, forKey: .color)
        try fields.encode(effect, forKey: .effect)
        try fields.encode(brightness, forKey: .brightness)
        try fields.encode(speed, forKey: .speed)
    }
}

extension KeyIndicator {
    package var event: BindingLight.Event? {
        switch self {
        case .press, .shortcut: .press
        case .agent(let state):
            switch state.phase {
            case .running: .working
            case .waiting: .waiting
            case .done: .done
            case .failed: .failed
            case .idle: .idle
            case .unknown: nil
            }
        }
    }

    /// Missing status never fabricates an activity color. Selection scales a
    /// user's chosen peak brightness, including for two keys under one cap.
    package func light(for pin: KeyBinding?) -> BindingLight? {
        guard let event, let color else { return nil }
        var light = pin?.light(for: event) ?? BindingLight(color: color)
        guard light.effect != .off else { return nil }
        light.brightness *= brightness
        return light
    }
}

extension BindingLight.Event {
    package func indicator(for trigger: ActionTrigger) -> KeyIndicator {
        switch self {
        case .press: trigger == .hold ? .shortcut : .press
        case .working: .agent(.init(phase: .running, focused: false))
        case .waiting: .agent(.init(phase: .waiting, focused: false))
        case .done: .agent(.init(phase: .done, focused: false))
        case .failed: .agent(.init(phase: .failed, focused: false))
        case .idle: .agent(.init(phase: .idle, focused: false))
        }
    }
}

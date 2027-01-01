import SwiftUI
import CreatorMicroMonitor

/// Temporary overrides live only while the preview is open. These cannot be encoded as pad commands.
struct LightingTrial: Equatable {
    enum Zone: Hashable { case underglow, backlight, key }
    enum Choice: Hashable {
        case saved, off, style(LightPattern.Style)

        var name: String {
            switch self {
            case .saved: return "As saved"
            case .off: return "Off"
            case .style(let style): return style.name
            }
        }
    }

    var zone = Zone.underglow
    var choice = Choice.saved
    var speed = 0.5
    var brightness = 0.9

    var choices: [Choice] {
        let base: [Choice] = [.saved, .off, .style(.effect(.solid)), .style(.effect(.rainbow)), .style(.effect(.breath))]
        return base + (zone == .key ? [.style(.softPulse)] : [.style(.effect(.snake)), .style(.effect(.gradient))])
    }

    func resolve(_ source: LightPattern?, for target: Zone, fallback: LightPattern?) -> LightPattern? {
        guard target == zone, choices.contains(choice) else { return source }
        switch choice {
        case .saved: return source
        case .off: return nil
        case .style(let style):
            let colors: [UInt32] = [source?.rgb ?? 0, fallback?.rgb ?? 0]
            let color: UInt32 = colors.first { $0 != 0 } ?? 0x2FADFF
            return LightPattern(style: style, rgb: color, brightness: brightness, speed: speed)
        }
    }
}

struct DisplayLighting {
    let ring: LightPattern?
    let keys: LightPattern?
    let selectedKey: LightPattern?

    init(saved: PadSavedLighting?, trial: LightingTrial = LightingTrial()) {
        let backlight = saved?.backlight.pattern
        let underglow = saved?.underglow.pattern
        ring = trial.resolve(underglow, for: .underglow, fallback: backlight)
        keys = trial.resolve(backlight, for: .backlight, fallback: underglow)
        selectedKey = trial.resolve(keys, for: .key, fallback: underglow)
    }

    func pattern(selected: Bool, indicator: KeyIndicator?, showAgentLights: Bool,
                 binding: KeyBinding? = nil) -> LightPattern? {
        let base = selected ? selectedKey : keys
        guard let indicator, let event = indicator.event else { return base }
        if event != .press && !showAgentLights { return base }
        if event == .press && binding?.light(for: event) == nil {
            // The cap draws the held shortcut through its face or along the rim.
            return indicator == .shortcut ? nil : base
        }
        guard let light = indicator.light(for: binding) else { return base }
        return light.pattern
    }

    static func shouldAnimate(in session: MonitorSession, visible: Bool, paused: Bool, reduceMotion: Bool) -> Bool {
        visible && !paused && !reduceMotion && !session.needsLayoutCheck && session.link == .connected
    }

    var moves: Bool {
        ring?.style.moves == true || keys?.style.moves == true || selectedKey?.style.moves == true
    }
}

/// Only the two drawing layers are on a clock. Controls, focus and press tracking stay outside it.
struct LightingFrames<Content: View>: View {
    let playing: Bool
    @ViewBuilder let draw: (TimeInterval) -> Content

    var body: some View {
        if playing {
            TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
                draw(context.date.timeIntervalSinceReferenceDate)
            }
        } else {
            draw(0)
        }
    }
}

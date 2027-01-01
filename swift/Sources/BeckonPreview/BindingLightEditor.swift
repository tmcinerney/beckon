import BeckonActions
import CreatorMicroMonitor
import SwiftUI

struct BindingLightDraft {
    let pin: KeyBinding
    private var changes = [BindingLight.Event: BindingLight]()

    init(_ pin: KeyBinding) {
        self.pin = pin
        for event in BindingLight.Event.allCases { changes[event] = pin.light(for: event) }
    }

    subscript(event: BindingLight.Event) -> BindingLight {
        get { changes[event] ?? BindingLight(color: event.indicator(for: pin.trigger).color ?? 0xffffff) }
        set { changes[event] = newValue }
    }

    func customized(_ event: BindingLight.Event) -> Bool { changes[event] != nil }
    mutating func reset(_ event: BindingLight.Event) { changes[event] = nil }

    func applying(to current: PadPreferences, in layout: InputLayout) -> PadPreferences? {
        guard current.binding(for: pin.id) == pin else { return nil }
        var next = current
        for event in BindingLight.Event.allCases where changes[event] != pin.light(for: event) {
            guard let previous = next.binding(for: pin.id),
                  next.setLight(changes[event], for: event, on: previous, in: layout) else { return nil }
        }
        return next == current ? nil : next
    }
}

/// Uses the enclosing settings draft. A colour change never writes the pad
/// or the file, and Cancel discards action, gesture and lighting together.
struct BindingLightEditor: View {
    let pin: KeyBinding
    let layout: InputLayout
    @Binding var preferences: PadPreferences
    let agents: Bool
    @State private var event: BindingLight.Event
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(pin: KeyBinding, layout: InputLayout, preferences: Binding<PadPreferences>, agents: Bool,
         event: BindingLight.Event = .press) {
        self.pin = pin
        self.layout = layout
        _preferences = preferences
        self.agents = agents
        _event = State(initialValue: agents ? event : .press)
    }

    private var draft: BindingLightDraft {
        let current = preferences.binding(for: pin.id)
        return BindingLightDraft(current?.target == pin.target ? current ?? pin : pin)
    }

    private func update(_ light: BindingLight?, for event: BindingLight.Event) {
        guard let saved = preferences.binding(for: pin.id), saved.target == pin.target,
              saved.keys == pin.keys, saved.gesture == pin.gesture else { return }
        var edits = BindingLightDraft(saved)
        if let light { edits[event] = light } else { edits.reset(event) }
        if let next = edits.applying(to: preferences, in: layout) { preferences = next }
    }

    private var current: Binding<BindingLight> {
        let selected = event
        return Binding(get: { draft[selected] }, set: { update($0, for: selected) })
    }

    private func label(_ event: BindingLight.Event) -> String {
        if event == .press { return pin.trigger == .hold ? "While held" : "On press" }
        return event.indicator(for: pin.trigger).label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if agents {
                    Picker("When", selection: $event) {
                        ForEach(BindingLight.Event.allCases, id: \.self) { event in Text(label(event)).tag(event) }
                    }
                } else {
                    Text(label(event)).font(.headline)
                }
                Spacer(minLength: 3)
                BindingLightSample(light: draft[event], keys: pin.keys, animate: !reduceMotion)
            }
            BindingLightFields(light: current).id(event)
            HStack {
                Button("Use default") { update(nil, for: event) }.disabled(!draft.customized(event))
                Spacer()
                Text(draft.customized(event) ? "Custom" : "Default").foregroundStyle(.secondary)
            }.font(.callout)
            if let outputHint {
                Text(outputHint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var outputHint: String? {
        let modes = [preferences.bluetoothKeyLighting, preferences.usbKeyLighting]
        if draft[event].effect == .off {
            return "Off leaves this key at the layer’s saved lighting for this event."
        }
        if modes.allSatisfy({ $0 == .off }) {
            return "Pad feedback is off. Change it in Device → Lighting and power."
        }
        if event != .press && !modes.contains(.agents) {
            return "Choose + Agents in Device → Lighting and power to show status between presses."
        }
        return nil
    }
}

private struct BindingLightSample: View {
    let light: BindingLight
    let keys: [Int]
    let animate: Bool

    var body: some View {
        let pattern = light.pattern
        LightingFrames(playing: animate && pattern?.style.moves == true) { time in
            let tint = pattern?.sample(at: 0, elapsed: time) ?? .clear
            RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.20).gradient)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint, lineWidth: 3))
                .shadow(color: tint, radius: 7)
        }
        .frame(width: keys.count > 1 ? 80 : 43, height: 43)
        .overlay(Text(keys.map(String.init).joined(separator: " + "))
            .font(.headline.monospacedDigit()).foregroundStyle(.white))
        .padding(.trailing, 6)
        .accessibilityHidden(true)
    }
}

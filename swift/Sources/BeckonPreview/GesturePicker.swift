import BeckonActions
import CreatorMicroMonitor
import SwiftUI

// Paired holds bypass the local tap classifier. The provider explains the resulting gesture.
extension KeyBinding {
    func gestureLabel(using descriptor: ActionDescriptor?) -> String {
        guard trigger == .hold, descriptor?.id == target.action else { return gesture.label }
        return descriptor?.instructions(target)?.gesture ?? gesture.label
    }
}

extension ActionChoice {
    var gestureLabel: String {
        trigger == .hold ? instructions?.gesture ?? "Hold" : "Tap"
    }
}

extension BindingGesture {
    var label: String {
        switch self {
        case .tap: "Tap"
        case .doubleTap: "Double tap"
        case .longPress: "Long press"
        case .hold: "Hold"
        }
    }

    var guidance: String {
        switch self {
        case .tap: "Release in under \(Self.holdMilliseconds) ms to run once."
        case .doubleTap: "Tap twice with less than \(Self.doubleTapGap) ms between presses."
        case .longPress: "Hold for at least \(Self.holdMilliseconds) ms, then release to run once."
        case .hold: "Press to start the shortcut. Release to end it."
        }
    }
}

/// One choice on one logical cap. A held shortcut must keep its paired edges.
struct GesturePicker: View {
    let pin: KeyBinding
    let layout: InputLayout
    @Binding var preferences: PadPreferences

    var body: some View {
        let choice = Binding(get: { pin.gesture }, set: { gesture in
            preferences.changeGesture(gesture, for: pin, in: layout)
        })
        VStack(alignment: .leading, spacing: 5) {
            Picker("Gesture", selection: choice) {
                ForEach(BindingGesture.allCases.filter { $0.trigger == pin.trigger }, id: \.self) { gesture in
                    Text(gesture.label).tag(gesture)
                }
            }
            .labelsHidden().pickerStyle(.segmented)
            .accessibilityLabel("Gesture for \(pin.keyLabel)")
            Text(pin.gesture.guidance).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

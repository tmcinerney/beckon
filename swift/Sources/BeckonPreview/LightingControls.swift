import CreatorMicroMonitor
import SwiftUI

struct LightingControls: View {
    let layer: PadLayer?
    @Binding var trial: LightingTrial
    @Binding var paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("Lighting preview", systemImage: "lightbulb").font(.headline)
            Picker("Zone", selection: Binding(get: { trial.zone }, set: { zone in
                var updated = trial
                updated.zone = zone
                updated.choice = .saved
                trial = updated
            })) {
                Text("Underglow").tag(LightingTrial.Zone.underglow)
                Text("Backlight").tag(LightingTrial.Zone.backlight)
            }
            .pickerStyle(.segmented).labelsHidden()

            Picker("Effect", selection: $trial.choice) {
                ForEach(trial.choices, id: \.self) { choice in
                    Text(choice.name).tag(choice)
                }
            }
            if case .style(let style) = trial.choice {
                slider("Brightness", value: $trial.brightness)
                if style.moves { slider("Speed", value: $trial.speed).disabled(reduceMotion) }
            }
            Text("Screen only. Underglow lights the inner ring and the case. Switch layers to reset the preview.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if reduceMotion {
                    Text("Reduce Motion is on").foregroundStyle(.secondary)
                } else {
                    Button {
                        paused.toggle()
                    } label: {
                        Label(paused ? "Play" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
                    }
                    .disabled(!paused && !DisplayLighting(saved: layer?.lighting, trial: trial).moves)
                    .help("Control animation in this window.")
                }
                Spacer()
                Button("Reset preview") { trial = LightingTrial() }.disabled(trial == LightingTrial())
            }
        }
        .controlSize(.small)
    }

    private func slider(_ label: String, value: Binding<Double>) -> some View {
        HStack {
            Text(label).frame(width: 72, alignment: .leading)
            Slider(value: value, in: 0...1) { Text(label) }
                .labelsHidden().accessibilityValue(value.wrappedValue.formatted(.percent))
            Text(value.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit().frame(width: 42, alignment: .trailing)
        }
        .font(.callout)
    }
}

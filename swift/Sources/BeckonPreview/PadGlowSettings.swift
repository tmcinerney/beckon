import CreatorMicroMonitor
import BeckonActions
import SwiftUI

extension PadPower {
    var symbol: String {
        if charging == true { return "bolt.fill" }
        guard let percent else { return "questionmark.circle" }
        let nearestQuarter = ((percent + 12) / 25) * 25
        return "battery.\(nearestQuarter)"
    }

    var summary: String {
        var parts = [String]()
        if let percent { parts.append("\(percent)%") }
        if let charging { parts.append(charging ? "Charging" : "Not charging") }
        return parts.joined(separator: " · ")
    }
}

extension GlowMode {
    var title: String {
        switch self {
        case .device: "Device"
        case .saved: "Layer preset"
        case .dim: "25% limit"
        }
    }
}

extension KeyLightingMode {
    var title: String {
        switch self {
        case .off: "Off"
        case .presses: "Presses only"
        case .agents: "Presses + agent status"
        }
    }
}

@MainActor
struct PadGlowSettings: View {
    @ObservedObject var monitor: PadMonitor
    @Binding var preferences: PadPreferences
    @Binding var pendingReview: MappingReview?
    let editable: Bool
    let reviewOrder: () -> Void
    let revert: RevertSettingsChanges
    var reviewsOnSave = false

    private var layout: InputLayout? { monitor.session.layout }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView { editor }
                .accessibilityRepresentation { editor }
            if preferences.hasLightingOverrides {
                layerReview
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            revert
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Pad lighting", systemImage: "lightbulb").font(.headline)
                Spacer()
                Text(monitor.session.label).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Connection")
                    Text("Ring and backlight")
                    Text("Key feedback")
                }.font(.callout.weight(.medium)).foregroundStyle(.secondary)
                row(.bluetooth)
                Divider().gridCellUnsizedAxes(.horizontal)
                row(.usb)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            detail("hand.tap", "Key feedback",
                   "With Presses, keys light only while held. Choose + Agents to show status between presses, even with the window closed. Bluetooth key lights use up to 25% brightness.")
            if preferences.bluetoothKeyLighting == .agents || preferences.usbKeyLighting == .agents {
                statusKey
            }
            detail("paintpalette", "Per-key effects",
                   "Select a key and open Key light in its binding editor to set its color and animation. Check your dictation app for recording status.")
            detail("circle.dotted", "Ring and backlight",
                   "Device uses the pad’s own effects. Layer preset sends the saved effects on each layer change. The 25% limit dims brighter presets.")
            if let power = monitor.session.power {
                Label("Battery at last check · \(power.summary)", systemImage: power.symbol)
            } else {
                Label("No battery reading for this connection", systemImage: "questionmark.circle")
            }
            if let status = monitor.glowStatus {
                Text(status.description)
            }
            if let report = monitor.keyLightReport {
                Text(report.summary).help(report.status.keyDescription)
            }
            Text("Applies after confirming the layer order. Key feedback follows the active bindings. The last colour can stay on the pad until it updates its lights.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(4)
    }

    @ViewBuilder private var layerReview: some View {
        if preferences.needsReview(for: layout) {
            Label(preferences.staleLayerSettingsMessage, systemImage: "exclamationmark.triangle")
        } else {
            switch LayerOrderReview(monitor: monitor, preferences: preferences) {
            case .available(let review) where pendingReview != review && !reviewsOnSave:
                Button("Review layer order…", action: reviewOrder).buttonStyle(.link)
            case .blocked(let guidance):
                Text(guidance).font(.callout).foregroundStyle(.secondary)
            default:
                EmptyView()
            }
        }
    }

    private func detail(_ symbol: String, _ title: String, _ info: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(info).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var statusKey: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                ForEach(agentLegend, id: \.label) { entry in
                    HStack(spacing: 4) {
                        if let color = entry.color {
                            Circle().fill(SavedLightEmission(rgb: color, strength: 1).color)
                                .frame(width: 9, height: 9).accessibilityHidden(true)
                        }
                        Text(entry.label)
                    }
                }
            }
            Text("By default, the focused agent key is brighter and turns violet when idle or done. Choose Presses to save battery.")
                .foregroundStyle(.secondary)
        }.font(.callout).padding(.leading, 30)
    }

    private var agentLegend: [KeyIndicator] {
        let phases: [ActionActivity.Phase] = [.running, .waiting, .done, .failed, .idle]
        return phases.map { .agent(.init(phase: $0, focused: false)) }
    }

    private func row(_ transport: Transport) -> some View {
        let selection = Binding(get: { preferences.glow(for: transport) }, set: { mode in
            preferences.setGlow(mode, for: transport, layout: layout)
            if !preferences.hasActiveLayerSettings { pendingReview = nil }
        })
        let keys = Binding(get: { preferences.keyLighting(for: transport) }, set: { mode in
            preferences.setKeyLighting(mode, for: transport, layout: layout)
            if !preferences.hasActiveLayerSettings { pendingReview = nil }
        })
        let noLayout = layout == nil || preferences.needsReview(for: layout)
        return GridRow {
            HStack(spacing: 6) {
                Circle().fill(monitor.session.transport == transport ? Color.green : Color.secondary.opacity(0.25))
                    .frame(width: 7, height: 7).accessibilityHidden(true)
                Text(transport.rawValue).fontWeight(.medium)
            }
            Picker("\(transport.rawValue) lighting", selection: selection) {
                ForEach(GlowMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(minWidth: 232, maxWidth: .infinity)
            .accessibilityLabel("\(transport.rawValue) lighting")
            .disabled(!editable || (selection.wrappedValue == .device && noLayout))
            Picker("\(transport.rawValue) key feedback", selection: keys) {
                Text("Off").tag(KeyLightingMode.off)
                Text("Presses").tag(KeyLightingMode.presses)
                Text("+ Agents").tag(KeyLightingMode.agents)
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.small)
            .frame(minWidth: 177, maxWidth: .infinity).accessibilityLabel("\(transport.rawValue) key feedback")
            .disabled(!editable || (keys.wrappedValue == .off && noLayout))
        }
    }
}

extension GlowStatus {
    var keyDescription: String {
        switch self {
        case .sent: "Waiting for a key light reply."
        case .accepted: "The pad acknowledged the key light request."
        case .rejected: "The pad declined key feedback. Reconnect before trying again."
        case .unavailable: "Key lighting is unavailable."
        case .unconfirmed: "Beckon couldn’t confirm the request. Check the lights."
        }
    }

    var description: String {
        switch self {
        case .sent: "Preview sent. No acknowledgement from the pad yet."
        case .accepted: "The pad acknowledged the last lighting preview."
        case .rejected: "The pad declined the lighting preview."
        case .unconfirmed: "Preview sent. The pad didn’t confirm the change."
        case .unavailable: "No complete lighting preset for this layer. No preview sent."
        }
    }
}

extension KeyLightReport {
    var summary: String {
        let label = count == 1 ? "1 key light" : "\(count) key lights"
        let operation = restoring ? "Reset" : "Update"
        let result = switch status {
        case .sent: "sent"
        case .accepted: "acknowledged"
        case .rejected: "declined"
        case .unavailable: "unavailable"
        case .unconfirmed: "unconfirmed"
        }
        return "\(label) · \(operation) \(result)"
    }
}

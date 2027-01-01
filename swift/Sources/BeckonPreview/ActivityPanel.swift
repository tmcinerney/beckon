import SwiftUI
import CreatorMicroMonitor

func pressDuration(_ ms: Int) -> String {
    ms < 1000 ? "\(ms) ms" : String(format: "%.2f s", Double(ms) / 1000)
}

struct PreviewMetric: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct GesturePanel: View {
    let rehearsal: PressRehearsal
    let done: () -> Void

    private var status: String {
        switch rehearsal.state {
        case .idle: return "Ready"
        case .pressed: return "Pressed"
        case .waitingForSecondTap: return "Waiting for a second tap…"
        case .held: return "Held"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Gesture test").font(.headline)
                Spacer()
                Button("Done", action: done).keyboardShortcut(.cancelAction)
            }
            Label(status, systemImage: "hand.tap").foregroundStyle(Color.accentColor)
            HStack(spacing: 4) {
                PreviewMetric(title: "Taps", value: "\(rehearsal.taps)")
                PreviewMetric(title: "Double taps", value: "\(rehearsal.doubleTaps)")
                PreviewMetric(title: "Holds", value: "\(rehearsal.holds)")
            }
            .padding(.vertical, 10).padding(.horizontal, 12)
            .background(Color.primary.opacity(0.048), in: RoundedRectangle(cornerRadius: 11))
            Text("Hold for \(rehearsal.holdMilliseconds) ms or tap twice less than 250 ms apart. Only this key counts.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct DeviceActivityButton: View {
    @ObservedObject var monitor: PadMonitor
    @ObservedObject private var outcomes: SessionOutcomes
    @State private var visible = false

    init(monitor: PadMonitor) {
        self.monitor = monitor
        self.outcomes = monitor.outcomes
    }

    var body: some View {
        Button {
            visible.toggle()
        } label: {
            Label("Activity", systemImage: "waveform.path.ecg")
        }
        .accessibilityValue(outcomes.agentLights?.accessibilitySummary(on: monitor.session.transport) ?? "")
        .help("Show connection history, presses and light requests across all layers.")
        .popover(isPresented: $visible) { DeviceActivity(monitor: monitor) }
    }
}

struct DeviceActivity: View {
    @ObservedObject var monitor: PadMonitor
    @State private var showingSummary = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showingSummary {
                Button("Back to activity") { showingSummary = false }
                    .buttonStyle(.link).padding(.top, 16).padding(.horizontal, 18)
                SessionSummary(monitor: monitor)
            } else {
                ActivityPanel(monitor: monitor, showingSummary: $showingSummary).padding(18)
            }
        }
        .frame(width: 394)
    }
}

private struct ActivityPanel: View {
    @ObservedObject var monitor: PadMonitor
    @Binding var showingSummary: Bool
    private var session: MonitorSession { monitor.session }
    private var light: KeyLightReport? { monitor.keyLightReport }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Device activity").font(.headline)
                Spacer()
                Button("Summary…") { showingSummary = true }
                    .buttonStyle(.link).controlSize(.small)
                    .help("See presses, actions and light requests across all layers.")
                Button("Clear all", action: monitor.resetCounts).buttonStyle(.link).controlSize(.small)
                    .disabled((session.history.isEmpty && light == nil) || session.keyHeld)
                    .help(session.keyHeld ? "Release all keys before clearing activity." :
                            "Clear activity, totals and light reports on every layer.")
            }
            HStack(spacing: 5) {
                Text(session.completed == 1 ? "1 completed press" : "\(session.completed) completed presses")
                if session.cancelled > 0 {
                    Text("·").accessibilityHidden(true)
                    Text("\(session.cancelled) cancelled")
                }
            }
            .monospacedDigit().font(.callout).foregroundStyle(.secondary)
            .help("Each press includes a key down and a release. \(session.rawEdges) signals received.")
            AgentLightDetails(outcomes: monitor.outcomes, transport: session.transport)
            if let light {
                Label(light.summary, systemImage: light.restoring ? "lightbulb" : "lightbulb.max")
                    .font(.callout).foregroundStyle(.secondary).help(light.status.keyDescription)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.history.isEmpty {
                Text("Layer changes and key activity appear here.")
                    .foregroundStyle(.secondary).padding(.top, 12)
            }
            ForEach(session.history.prefix(4)) { item in activityRow(item) }
        }
    }

    private func activityRow(_ item: Reading) -> some View {
        let symbol: String
        switch item.kind {
        case .layer: symbol = "square.3.layers.3d"
        case .attached: symbol = "cable.connector"
        case .detached: symbol = "cable.connector.slash"
        case .down: symbol = "arrow.down.circle.fill"
        case .up: symbol = "arrow.up.circle"
        case .cancelled: symbol = "xmark.circle"
        case .ignored: symbol = "questionmark.circle"
        }
        let label = item.pair.map { "\($0.label) · " } ?? item.key.map { "Key \($0) · " } ?? ""
        let detail = item.duration.map(pressDuration) ?? item.route
            ?? item.position.map { item.kind == .layer ? String($0.layer) : "Layer \($0.layer)" }
            ?? item.transport?.rawValue ?? "Pad"
        return HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 17)
                .foregroundStyle(item.kind == .down ? Color.blue : Color.secondary)
                .accessibilityHidden(true)
            Text(label + item.kind.rawValue)
            Spacer(minLength: 4)
            Text(detail).foregroundStyle(.secondary).monospacedDigit()
        }
        .lineLimit(1).frame(height: 25).accessibilityElement(children: .combine)
    }
}

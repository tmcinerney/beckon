import CreatorMicroMonitor
import SwiftUI

struct SessionSummary: View {
    @ObservedObject var monitor: PadMonitor
    @ObservedObject private var outcomes: SessionOutcomes

    init(monitor: PadMonitor) {
        self.monitor = monitor
        self.outcomes = monitor.outcomes
    }

    var body: some View {
        let counts = outcomes.counts
        let session = monitor.session
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Session summary").font(.title3.weight(.semibold))
                Spacer()
                Text(session.transport?.rawValue ?? "Disconnected").foregroundStyle(.secondary)
            }
            Text("Totals since launch or Clear all, across all layers.")
                .font(.callout).foregroundStyle(.secondary)
            VStack(spacing: 9) {
                row("hand.tap", "Completed presses", "\(session.completed)")
                if session.cancelled > 0 {
                    row("xmark.circle", "Cancelled presses", "\(session.cancelled)")
                }
                row("mic", "Held shortcuts", "\(counts.holds) down · \(counts.releases) up")
                if counts.interrupted > 0 {
                    row("exclamationmark.circle", "Released on interruption", "\(counts.interrupted)")
                }
                row("macwindow", "Focus bindings", "\(counts.foreground) in front · \(counts.background) in background")
                if counts.shortcuts > 0 {
                    row("paperplane", "Requests submitted", "\(counts.shortcuts)")
                }
                if counts.failures > 0 {
                    row("exclamationmark.triangle", "Failed or unconfirmed actions", "\(counts.failures)")
                }
            }
            .padding(12)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            AgentLightDetails(outcomes: outcomes, transport: session.transport)
            Text("Latest key light requests").font(.headline)
            if outcomes.lastUpdate == nil && outcomes.lastRestore == nil && outcomes.agentLights == nil {
                Text("No requests yet. Turn on key feedback in Lighting, confirm layer order and use an enabled key.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let update = outcomes.lastUpdate { receipt(update) }
            if let restore = outcomes.lastRestore { receipt(restore) }
            Divider()
            Text("Check the dictation app for recording status and the pad for visible light.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(18)
        .frame(width: 394)
    }

    private func row(_ symbol: String, _ label: String, _ value: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).frame(width: 17).foregroundStyle(.secondary)
            Text(label)
            Spacer(minLength: 6)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
        }.font(.callout).accessibilityElement(children: .combine)
    }

    private func receipt(_ value: SessionOutcomes.Lights) -> some View {
        let report = value.report
        return HStack(spacing: 8) {
            Image(systemName: report.status.symbol)
                .foregroundStyle(report.status.color).frame(width: 17)
            Text(report.summary)
            Spacer(minLength: 6)
            Text("Layer \(value.layer)").foregroundStyle(.secondary)
        }
        .font(.callout)
        .help(report.status.keyDescription)
        .accessibilityElement(children: .combine)
    }
}

private extension GlowStatus {
    var symbol: String {
        switch self {
        case .sent: "clock"
        case .accepted: "checkmark.circle.fill"
        case .unconfirmed: "questionmark.circle"
        case .rejected, .unavailable: "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .sent, .unconfirmed: .secondary
        case .accepted: .green
        case .rejected, .unavailable: .orange
        }
    }
}

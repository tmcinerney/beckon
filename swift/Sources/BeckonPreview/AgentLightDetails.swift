import CreatorMicroMonitor
import SwiftUI

struct AgentLightDetails: View {
    @ObservedObject var outcomes: SessionOutcomes
    let transport: Transport?

    var body: some View {
        if let lights = outcomes.agentLights {
            VStack(alignment: .leading, spacing: 5) {
                Text(lights.title).fontWeight(.medium)
                ForEach(lights.rows(on: transport), id: \.self) { line in
                    Text(line).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            .help("The pad can confirm a request. Check the keys themselves for visible light.")
        }
    }
}

extension AgentLightSummary {
    fileprivate var title: String { "Agent lights on entry · Layer \(layer)" }

    fileprivate func rows(on transport: Transport?) -> [String] {
        let order: [GlowStatus] = [.accepted, .sent, .unconfirmed, .rejected, .unavailable]
        var lines: [String] = order.compactMap { state in
            let keys = statuses.keys.filter { statuses[$0] == state }.sorted()
            guard !keys.isEmpty else { return nil }
            let prefix = keys.count == 1 ? "Key" : "Keys"
            let result = switch state {
            case .accepted: "Acknowledged"
            case .sent: "Waiting"
            case .unconfirmed: "Unconfirmed"
            case .rejected: "Declined"
            case .unavailable: "Unavailable"
            }
            return "\(prefix) \(keys.map(String.init).joined(separator: ", ")) · \(result)"
        }
        if transport == .bluetooth, statuses.values.contains(.accepted) {
            lines.append("Lights can stay dark after the pad receives colours over Bluetooth. A wake-up press can also run the key’s action.")
        }
        return lines
    }

    func accessibilitySummary(on transport: Transport?) -> String {
        ([title] + rows(on: transport)).joined(separator: ". ")
    }
}

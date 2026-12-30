/// Presentation hints for the shipped ChatGPT layout. These codes cannot
/// tell us the user's assigned action, chat, or current LED state.
package struct VendorLegend: Sendable {
    package let name: String
    package let title: String
    package let symbol: String?
    package let source = "ChatGPT default"
    private let codes: String

    package var detail: String { source + " · " + codes }
    package var label: String { name + " · " + detail }

    /// Agent and mic codes are routed by the native host regardless of the
    /// layer name, slot position or current contents of the host's settings.
    package static func offersChatGPTHandoff(for bindings: [PadBinding]) -> Bool {
        guard bindings.allSatisfy({ $0.kind == .vendorIntegration }) else { return false }
        return switch Mapping(bindings.map(\.code)) {
        case .agent, .microphone: true
        default: false
        }
    }

    package init?(_ bindings: [PadBinding]) {
        guard bindings.allSatisfy({ $0.kind == .vendorIntegration && $0.icon == nil }),
              let mapping = Mapping(bindings.map(\.code)) else { return nil }
        codes = bindings.map(\.detail).joined(separator: " + ")
        switch mapping {
        case .agent(let number):
            name = "Agent key \(number)"
            title = String(number)
            symbol = nil
        case .speed:
            name = "Cycle speed"
            title = ""
            symbol = "bolt"
        case .approve:
            name = "Approve"
            title = ""
            symbol = "checkmark.circle"
        case .reject:
            name = "Reject"
            title = ""
            symbol = "xmark.circle"
        case .branch:
            name = "Branch chat"
            title = ""
            symbol = "arrow.triangle.branch"
        case .microphone(defaultLegend: true):
            name = "Push to talk"
            title = ""
            symbol = "mic"
        case .send:
            name = "Send message"
            title = ""
            symbol = "paperplane"
        case .microphone(defaultLegend: false): return nil
        }
    }

    private enum Mapping {
        case agent(Int), speed, approve, reject, branch, microphone(defaultLegend: Bool), send

        init?(_ codes: [String]) {
            switch codes {
            case ["KV_OAI_AG00"]: self = .agent(1)
            case ["KV_OAI_AG01"]: self = .agent(2)
            case ["KV_OAI_AG02"]: self = .agent(3)
            case ["KV_OAI_AG03"]: self = .agent(4)
            case ["KV_OAI_AG04"]: self = .agent(5)
            case ["KV_OAI_AG05"]: self = .agent(6)
            case ["KV_OAI_ACT06"]: self = .speed
            case ["KV_OAI_ACT07"]: self = .approve
            case ["KV_OAI_ACT08"]: self = .reject
            case ["KV_OAI_ACT09"]: self = .branch
            case ["KV_OAI_ACT10"], ["KV_OAI_ACT10", "KV_OAI_ACT11"]: self = .microphone(defaultLegend: true)
            case ["KV_OAI_ACT11"], ["KV_OAI_ACT11", "KV_OAI_ACT10"]: self = .microphone(defaultLegend: false)
            case ["KV_OAI_ACT12"]: self = .send
            default: return nil
            }
        }
    }
}

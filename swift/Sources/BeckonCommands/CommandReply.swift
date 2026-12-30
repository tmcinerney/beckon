import Foundation

/// Never include shortcut contents, arbitrary configuration or provider parameters.
package struct CommandReply: Codable, Equatable, Sendable {
    package struct Agent: Codable, Equatable, Sendable {
        package let id: String
        package let provider: String
        package let title: String
        package let detail: String
        package let state: String

        package init(id: String, provider: String, title: String, detail: String, state: String) {
            self.id = id
            self.provider = provider
            self.title = title
            self.detail = detail
            self.state = state
        }
    }

    package struct Layer: Codable, Equatable, Sendable {
        package let layer: Int
        package let name: String
        package let keys: [Slot]

        package init(layer: Int, name: String, keys: [Slot]) {
            self.layer = layer
            self.name = name
            self.keys = keys
        }
    }

    package struct Slot: Codable, Equatable, Sendable {
        package enum State: String, Codable, Sendable { case free, bound, occupied, merged, unavailable }
        package let key: Int
        package let state: State
        package let active: Bool
        package let agentID: String?
        package let title: String?

        package init(key: Int, state: State, active: Bool = false, agentID: String? = nil, title: String? = nil) {
            self.key = key
            self.state = state
            self.active = active
            self.agentID = agentID
            self.title = title
        }
    }

    package enum Outcome: String, Codable, Sendable {
        case status, agents, wouldBind, wouldRelease, alreadyBound, bound, released, savedForReview, error
    }

    package let outcome: Outcome
    package let message: String
    package var profile: Int?
    package var onPad: Int?
    package var layers: [Layer]?
    package var agents: [Agent]?
    package var layer: Int?
    package var key: Int?
    package var agentID: String?
    package var active: Bool?

    package init(_ outcome: Outcome, _ message: String) {
        self.outcome = outcome
        self.message = message
    }

    package func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let result = try? encoder.encode(self), result.count <= 1_048_576 else {
            return Data(#"{"outcome":"error","message":"Response exceeds the size limit."}"#.utf8)
        }
        return result
    }
}

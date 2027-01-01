import Foundation
import BeckonActions

/// Historical file schema, readable even when its original provider is absent.
/// No client, discovery, action provider or application dependencies.
package struct V1Pane: Hashable, Codable, Sendable {
    package let hostID: String
    package let sessionID: String
    package let windowID: String
    package let blockID: String
    package let program: String

    enum CodingKeys: String, CodingKey, CaseIterable {
        case hostID, sessionID, windowID, blockID, program
    }

    package static let fieldCount = CodingKeys.allCases.count

    package init(hostID: String, sessionID: String, windowID: String, blockID: String, program: String) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.windowID = windowID
        self.blockID = blockID
        self.program = program
    }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.reference == rhs.reference }

    package var isValid: Bool {
        UUID(uuidString: hostID) != nil &&
            Self.validID(sessionID, kind: "session") && Self.validID(windowID, kind: "window") &&
            Self.validID(blockID, kind: "block") && !program.isEmpty && program.utf8.count <= 96 &&
            program.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    package static func validID(_ id: String, kind: String) -> Bool {
        let prefix = kind + ":"
        return id.hasPrefix(prefix) && UUID(uuidString: String(id.dropFirst(prefix.count))) != nil
    }
}

/// Version 1 of pad-layout.json stored this typed destination directly.
extension V1Pane {
    package static let actionID = ActionID(rawValue: "rex.focus")!

    package var reference: ActionReference {
        ActionReference(action: Self.actionID, parameters: [
            "hostID": hostID, "sessionID": sessionID, "windowID": windowID,
            "blockID": blockID, "program": program
        ])
    }

    package init?(_ reference: ActionReference) {
        let fields = reference.parameters
        guard reference.action == Self.actionID, fields.count == Self.fieldCount,
              let host = fields["hostID"], let session = fields["sessionID"],
              let window = fields["windowID"], let block = fields["blockID"],
              let program = fields["program"] else { return nil }
        self.init(hostID: host, sessionID: session, windowID: window, blockID: block, program: program)
    }
}

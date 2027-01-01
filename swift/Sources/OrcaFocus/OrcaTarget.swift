import BeckonActions
import Foundation

struct OrcaTarget: Hashable, Sendable {
    enum Surface: String, Hashable, Sendable {
        case terminal, chat

        var title: String { self == .chat ? "Orca chat" : "Orca terminal agent" }
        var detail: String { self == .chat ? "Native chat" : "Terminal agent" }
    }

    static let actionID = ActionID(rawValue: "app.orca.focus")!
    let surface: Surface
    let session: String
    let pane: String

    var reference: ActionReference {
        .init(action: Self.actionID, parameters: [
            "surface": surface.rawValue, "session": session, "pane": pane,
        ])
    }

    init?(surface: Surface, session: String, pane: String) {
        let keys = pane.split(separator: ":", omittingEmptySubsequences: false)
        guard Self.uuid(session), keys.count == 2,
              Self.token(String(keys[0])), Self.uuid(String(keys[1])) else { return nil }
        self.surface = surface
        self.session = session
        self.pane = pane
    }

    init?(_ reference: ActionReference) {
        guard reference.action == Self.actionID, reference.parameters.count == 3,
              let kind = reference.parameters["surface"], let surface = Surface(rawValue: kind),
              let session = reference.parameters["session"], let pane = reference.parameters["pane"]
        else { return nil }
        self.init(surface: surface, session: session, pane: pane)
    }

    static func token(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func uuid(_ value: String) -> Bool {
        value.utf8.count == 36 && token(value) && UUID(uuidString: value) != nil
    }

    static func label(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.prefix(240).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
        }
        let words = String(String.UnicodeScalarView(trimmed)).split(whereSeparator: \.isWhitespace)
        let result = words.joined(separator: " ").prefix(96)
        return result.isEmpty ? nil : String(result)
    }
}

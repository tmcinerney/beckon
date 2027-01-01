import Foundation

/// Wire messages are a flat, versioned argument list. Both sides use the same
/// strict parser. Only the client can expand --here from the local environment.
package struct CommandRequest: Equatable, Sendable {
    package enum Verb: String, Sendable { case status, agents, bind, release }

    package enum Key: Equatable, Sendable {
        case number(Int)
        case firstFree
    }

    package enum Destination: Equatable, Sendable {
        case agent(String)
        case terminal(variable: String, handle: String)
    }

    package struct Change: Equatable, Sendable {
        package let profile: Int?
        package let layer: Int
        package let key: Key
        package let destination: Destination
        package let expectedAgent: String?
        package let dryRun: Bool
    }

    package let verb: Verb
    package let change: Change?
    static let version = "beckon.commands.v1"

    package struct Problem: LocalizedError, Equatable {
        let message: String
        package var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    package init(arguments: [String], terminalEnvironment: [String: String]) throws {
        try self.init(arguments, environment: terminalEnvironment)
    }

    package init(data: Data) throws {
        guard data.count <= 16_384, let fields = try? JSONDecoder().decode([String].self, from: data),
              fields.first == Self.version else { throw Problem("Unsupported Beckon command. Use the CLI in this app.") }
        try self.init(Array(fields.dropFirst()), environment: nil)
    }

    package func encoded() throws -> Data {
        var fields = [Self.version, verb.rawValue]
        if let change {
            if let profile = change.profile { fields += ["--profile", String(profile)] }
            fields += ["--layer", String(change.layer)]
            switch change.key {
            case .number(let n): fields += ["--key", String(n)]
            case .firstFree: fields += ["--first-free"]
            }
            switch change.destination {
            case .agent(let id): fields += ["--agent", id]
            case .terminal(let variable, let handle): fields += ["--terminal", variable, handle]
            }
            if let expected = change.expectedAgent { fields += ["--expect", expected] }
            if change.dryRun { fields.append("--dry-run") }
        }
        return try JSONEncoder().encode(fields)
    }

    private init(_ arguments: [String], environment: [String: String]?) throws {
        guard let first = arguments.first, let verb = Verb(rawValue: first) else {
            throw Problem("Expected status, agents, bind or release. See beckonctl --help.")
        }
        self.verb = verb
        guard verb == .bind || verb == .release else {
            guard arguments.count == 1 else { throw Problem("Unexpected options for \(first).") }
            change = nil
            return
        }

        var profile: Int?
        var layer: Int?
        var key: Key?
        var target: Destination?
        var expected: String?
        var preview = false
        var options = arguments.dropFirst().makeIterator()
        while let flag = options.next() {
            switch flag {
            case "--profile" where profile == nil:
                guard let text = options.next(), let n = UInt16(text), String(n) == text else {
                    throw Problem("Use the profile number returned by status.")
                }
                profile = Int(n)
            case "--layer" where layer == nil:
                guard let text = options.next(), let n = Int(text), String(n) == text, (1...6).contains(n)
                else { throw Problem("Choose a layer number from 1 to 6 in the active profile.") }
                layer = n
            case "--key" where key == nil:
                guard let text = options.next(), let n = Int(text), String(n) == text, (1...6).contains(n)
                else { throw Problem("Choose one agent key from 1 to 6.") }
                key = .number(n)
            case "--first-free" where key == nil && verb == .bind: key = .firstFree
            case "--agent" where target == nil:
                guard let id = options.next(), Self.validToken(id) else {
                    throw Problem("Use the exact agent ID from beckonctl agents.")
                }
                target = .agent(id)
            case "--terminal" where target == nil && environment == nil:
                guard let variable = options.next(), Self.validToken(variable),
                      let id = options.next(), Self.validToken(id) else { throw Problem("Invalid terminal identity.") }
                target = .terminal(variable: variable, handle: id)
            case "--here" where target == nil && environment != nil:
                guard let environment, environment.count == 1, let (variable, id) = environment.first,
                      Self.validToken(variable), Self.validToken(id) else {
                    throw Problem("This terminal has no unique identity. Use beckonctl agents and --agent ID.")
                }
                target = .terminal(variable: variable, handle: id)
            case "--expect" where expected == nil:
                guard let id = options.next(), id.utf8.count == 64,
                      id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw Problem("Use the full agentID from the --here preview.")
                }
                expected = id
            case "--dry-run" where !preview: preview = true
            default: throw Problem("Unknown, conflicting or repeated option. See beckonctl --help.")
            }
        }
        guard let layer, let key, let target else {
            throw Problem("Choose --layer, --key (or --first-free for bind), and --here or --agent ID.")
        }
        if case .agent = target, expected != nil { throw Problem("--expect requires --here.") }
        change = Change(profile: profile, layer: layer, key: key, destination: target,
                        expectedAgent: expected, dryRun: preview)
    }

    private static func validToken(_ text: String) -> Bool {
        (1...512).contains(text.utf8.count) && text.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) ||
            (48...57).contains($0) || [45, 46, 58, 95].contains($0)
        } && !text.hasPrefix("-")
    }
}

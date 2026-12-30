import Foundation

/// A stable action name, independent of a layer's label, position and app link.
public struct ActionID: Hashable, Sendable, RawRepresentable, Codable {
    public let rawValue: String

    public init?(rawValue: String) {
        guard (1...96).contains(rawValue.utf8.count), rawValue.contains("."),
              rawValue.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ part in
                  !part.isEmpty && part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        self.rawValue = rawValue
    }
}

/// Only identifiers are saved. The app obtains an executable operation from
/// fresh discovery, never from a file, command name or provider-supplied URL.
public struct ActionReference: Hashable, Sendable {
    public let action: ActionID
    public let parameters: [String: String]

    public init(action: ActionID, parameters: [String: String]) {
        self.action = action
        self.parameters = parameters
    }

    /// Client IDs are opaque. Swift strings consider canonically equivalent
    /// Unicode spellings equal, but a provider can assign them to different items.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.action == rhs.action, lhs.parameters.count == rhs.parameters.count else { return false }
        return lhs.parameters.allSatisfy { key, value in
            guard let index = rhs.parameters.index(forKey: key) else { return false }
            let other = rhs.parameters[index]
            return key.utf8.elementsEqual(other.key.utf8) && value.utf8.elementsEqual(other.value.utf8)
        }
    }
}

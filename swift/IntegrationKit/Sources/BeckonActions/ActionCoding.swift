import Foundation

extension ActionReference: Codable {
    /// Session bindings need an explicit destination. A general action can
    /// be fully identified by its action ID alone.
    public var isValidAgentTarget: Bool { !parameters.isEmpty && isValid }

    public var isValid: Bool {
        return parameters.count <= 16 && parameters.allSatisfy {
            (1...64).contains($0.key.utf8.count) && (1...512).contains($0.value.utf8.count) &&
                $0.key.rangeOfCharacter(from: .controlCharacters) == nil &&
                $0.value.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    private enum Field: String, CodingKey, CaseIterable { case action, parameters }

    public var fieldCount: Int { Field.allCases.count + parameters.count }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        self.init(action: try fields.decode(ActionID.self, forKey: .action),
                  parameters: try fields.decode([String: String].self, forKey: .parameters))
        guard isValid else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Invalid action destination."))
        }
    }

    public func encode(to encoder: Encoder) throws {
        guard isValid else {
            throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath,
                                                         debugDescription: "Invalid action destination."))
        }
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode(action, forKey: .action)
        try fields.encode(parameters, forKey: .parameters)
    }
}

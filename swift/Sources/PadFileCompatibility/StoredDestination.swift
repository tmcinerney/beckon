import BeckonActions
import Foundation

/// Preserve files written before providers had a general action format.
/// A decoded record never grants permission to execute an action.
@propertyWrapper
package struct StoredDestination: Codable, Equatable, Sendable {
    package let wrappedValue: ActionReference
    package init(wrappedValue: ActionReference) { self.wrappedValue = wrappedValue }

    package var usesOriginalFormat: Bool { wrappedValue.action == V1Pane.actionID }
    package var fieldCount: Int { usesOriginalFormat ? V1Pane.fieldCount : wrappedValue.fieldCount }
    package var isValid: Bool {
        usesOriginalFormat ? V1Pane(wrappedValue)?.isValid == true : wrappedValue.isValid
    }

    private enum Field: String, CodingKey { case action, parameters }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        if fields.contains(.action) || fields.contains(.parameters) {
            wrappedValue = try ActionReference(from: decoder)
            guard !usesOriginalFormat else {
                throw DecodingError.dataCorruptedError(forKey: .action, in: fields,
                                                       debugDescription: "Use the original target format for this action.")
            }
        } else {
            wrappedValue = try V1Pane(from: decoder).reference
        }
        guard isValid else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Invalid action destination."))
        }
    }

    package func encode(to encoder: Encoder) throws {
        guard isValid else {
            throw EncodingError.invalidValue(wrappedValue, .init(codingPath: encoder.codingPath,
                                                              debugDescription: "Invalid action destination."))
        }
        if let pane = V1Pane(wrappedValue) {
            try pane.encode(to: encoder)
        } else {
            try wrappedValue.encode(to: encoder)
        }
    }
}

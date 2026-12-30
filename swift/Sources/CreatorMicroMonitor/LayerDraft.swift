import BeckonActions

/// A portable description of bound controls from one layer. Local destinations
/// and the layout used to review them belong to PadPreferences.
package struct LayerDraft: Codable, Equatable, Sendable {
    package struct Entry: Codable, Equatable, Sendable {
        package let keys: [Int]
        package let action: ActionID
        package let gesture: BindingGesture
    }

    enum Problem: Error, Equatable {
        case invalidKeys([Int])
        case overlappingKey(Int)
    }

    private enum CodingKeys: String, CodingKey { case entries }

    package let entries: [Entry]

    package init(exporting layer: LayerPosition, from preferences: PadPreferences) throws {
        let entries = try preferences.bindings.filter { $0.id.position == layer }.map { pin in
            guard preferences.members(of: pin.id.number) == pin.keys else { throw Problem.invalidKeys(pin.keys) }
            return Entry(keys: pin.keys, action: pin.target.action, gesture: pin.gesture)
        }
        try self.init(entries: entries)
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(entries: fields.decode([Entry].self, forKey: .entries))
    }

    private init(entries: [Entry]) throws {
        var occupied = Set<Int>()
        for entry in entries {
            let keys = entry.keys
            switch keys.count {
            case 1 where KeypadGeometry.keyNumbers.contains(keys[0]):
                break
            case 2 where KeyPair(keys[0], keys[1])?.numbers == keys:
                break
            default:
                throw Problem.invalidKeys(keys)
            }
            for key in keys where !occupied.insert(key).inserted {
                throw Problem.overlappingKey(key)
            }
        }
        self.entries = entries.sorted { $0.keys[0] < $1.keys[0] }
    }

    /// The caller supplies a selection from fresh local discovery. An unknown
    /// action remains a draft entry until a compatible choice is available.
    @discardableResult
    package func remap(key number: Int, to choice: ActionChoice, on layer: LayerPosition,
                       in layout: InputLayout, editing preferences: inout PadPreferences) -> Bool {
        guard let entry = entries.first(where: { $0.keys.contains(number) }),
              entry.action == choice.id.action, entry.gesture.trigger == choice.trigger,
              entry.keys == preferences.members(of: number) else { return false }
        return preferences.bind(choice, to: PhysicalKey(position: layer, number: number), in: layout, gesture: entry.gesture)
    }
}

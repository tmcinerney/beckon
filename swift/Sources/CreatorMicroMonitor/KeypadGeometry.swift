package enum PadControl: Hashable, Sendable {
    case dial, key(Int), stick, sensor
}

package enum KeypadGeometry {
    /// One-based ordinals accepted by the live layer selector.
    package static let liveLayers = 1...6
    /// Slots offered by quick setup and the single-agent request format.
    package static let agentKeys = 1...6

    private static let rows: [[PadControl]] = [
        [.dial, .key(1), .key(2), .stick],
        [.key(3), .key(4), .key(5), .key(6)],
        [.key(7), .key(8), .key(9), .key(10)],
        [.sensor, .key(11), .key(12), .key(13)],
    ]

    package static let slots = rows.flatMap { $0 }
    package static let rowCount = rows.count
    package static let columnCount = rows[0].count

    private static let keyRows: [[Int]] = rows.map { row in
        row.compactMap { control in
            guard case .key(let number) = control else { return nil }
            return number
        }
    }

    static let keyNumbers = keyRows.flatMap { $0 }
    private static let keySlots: [Int: Int] = Dictionary(uniqueKeysWithValues: slots.enumerated().compactMap { slot, control in
        guard case .key(let number) = control else { return nil }
        return (number, slot)
    })

    static func matchesKeymap(_ keymap: [[String]]) -> Bool {
        keymap.map(\.count) == keyRows.map(\.count)
    }

    static func keyLocation(_ number: Int) -> (row: Int, column: Int)? {
        guard let slot = keySlots[number] else { return nil }
        return (slot / columnCount, slot % columnCount)
    }
}

package struct KeyPair: Hashable, Sendable {
    package let first: Int
    package let second: Int
    package let vertical: Bool

    package init?(_ a: Int, _ b: Int) {
        guard let start = KeypadGeometry.keyLocation(a), let end = KeypadGeometry.keyLocation(b),
              abs(start.row - end.row) + abs(start.column - end.column) == 1 else { return nil }
        first = min(a, b)
        second = max(a, b)
        vertical = start.column == end.column
    }

    package var numbers: [Int] { [first, second] }

    package static func neighbours(of key: Int) -> [KeyPair] {
        KeypadGeometry.keyNumbers.compactMap { KeyPair(key, $0) }
    }

    package func contains(_ number: Int) -> Bool { number == first || number == second }

    func intersects(_ other: Self) -> Bool { contains(other.first) || contains(other.second) }
}

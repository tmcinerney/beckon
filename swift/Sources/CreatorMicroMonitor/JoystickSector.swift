import Foundation

/// Input measures clockwise turns from the right. An arc can cross zero.
package struct JoystickSector: Sendable, Equatable {
    package struct Arc: Sendable, Equatable {
        package let start: Double
        package let extent: Double
        package var center: Double { (start + extent / 2).truncatingRemainder(dividingBy: 1) }

        init?(start: Double?, end: Double?) {
            guard let start, let end, (0...1).contains(start), (0...1).contains(end) else { return nil }
            let length = end > start ? end - start : 1 - start + end
            guard start != end, length > 0 else { return nil }
            self.start = start == 1 ? 0 : start
            self.extent = length
        }
    }

    package let arc: Arc?
    package let binding: PadBinding?
}

/// Retain the position of a malformed sector without inventing a direction or binding.
/// Even unreadable arcs still participate in the independent route collision check.
struct SavedSector: Decodable {
    private enum Field: CodingKey { case k, a1, a2 }
    let arc: JoystickSector.Arc?
    let code: String?

    init(from decoder: Decoder) throws {
        let record = try? decoder.container(keyedBy: Field.self)
        let start = try? record?.decode(Double.self, forKey: .a1)
        let end = try? record?.decode(Double.self, forKey: .a2)
        arc = JoystickSector.Arc(start: start, end: end)
        code = try? record?.decode(String.self, forKey: .k)
    }

    func resolve(_ binding: (String) -> PadBinding) -> JoystickSector {
        JoystickSector(arc: arc, binding: code.flatMap { $0.isEmpty ? nil : binding($0) })
    }
}

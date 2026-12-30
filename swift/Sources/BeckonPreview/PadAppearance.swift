import CreatorMicroMonitor
import SwiftUI

/// Physical caps belong to the whole pad. A wide cap can be removed and
/// refitted without overwriting either of the single caps it replaces.
struct CapPosition: Equatable, Sendable {
    fileprivate let id: String
    fileprivate let first: Int

    init?(_ face: ControlPresentation) {
        guard case .key(let number) = face.id else { return nil }
        first = face.pair?.first ?? number
        id = face.pair.map { "\($0.first)+\($0.second)" } ?? String(number)
    }
}

enum CapFinish: String, CaseIterable, Codable, Sendable {
    case black, white, frosted

    var title: String { rawValue.capitalized }
}

struct PadAppearance: Equatable, Codable, Sendable {
    enum Shell: String, Codable, Sendable { case black, white }

    var shell: Shell = .black
    var frostedFrame = false
    // The original mixed preview uses six light caps and dark command keys.
    var defaultFinish: CapFinish?
    private var finishes: [String: CapFinish] = [:]

    init() {}

    func base(for position: CapPosition) -> CapFinish {
        defaultFinish ?? (KeypadGeometry.agentKeys.contains(position.first) ? .frosted : .black)
    }

    func finish(for position: CapPosition) -> CapFinish {
        finishes[position.id] ?? base(for: position)
    }

    func customized(_ position: CapPosition) -> Bool {
        finishes[position.id] != nil
    }

    mutating func set(_ finish: CapFinish?, for position: CapPosition) {
        finishes[position.id] = finish
    }
}

/// Cosmetic changes must never invalidate a reviewed setup or touch Input.
struct AppearancePreferences {
    static let key = "preview.padAppearance.v1"
    let defaults: UserDefaults

    var value: PadAppearance {
        get {
            defaults.data(forKey: Self.key).flatMap {
                try? JSONDecoder().decode(PadAppearance.self, from: $0)
            } ?? PadAppearance()
        }
        nonmutating set {
            if newValue == PadAppearance() {
                defaults.removeObject(forKey: Self.key)
            } else if let encoded = try? JSONEncoder().encode(newValue) {
                defaults.set(encoded, forKey: Self.key)
            }
        }
    }
}

private enum PadAppearanceKey: EnvironmentKey {
    static let defaultValue = PadAppearance()
}

extension EnvironmentValues {
    var padAppearance: PadAppearance {
        get { self[PadAppearanceKey.self] }
        set { self[PadAppearanceKey.self] = newValue }
    }
}

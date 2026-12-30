import Foundation

package enum LayerFocusDelay: String, Codable, CaseIterable, Sendable {
    case quick, standard, relaxed

    var duration: Duration {
        switch self {
        case .quick: .milliseconds(250)
        case .standard: .milliseconds(600)
        case .relaxed: .seconds(1)
        }
    }
}

package struct PadPreferences: Equatable, Sendable {
    package var wideCaps: [KeyPair] = []
    package var followApplications = false
    package var focusLinkedApplications = false
    package var layerFocusDelay: LayerFocusDelay = .standard
    package fileprivate(set) var bluetoothGlow: GlowMode = .device
    package fileprivate(set) var usbGlow: GlowMode = .device
    package fileprivate(set) var bluetoothKeyLighting: KeyLightingMode = .off
    package fileprivate(set) var usbKeyLighting: KeyLightingMode = .off
    var linkOverrides = [LayerAppOverride]()
    package var layoutRevision: String?
    package internal(set) var bindings: [KeyBinding] = []

    package init() {}

    package func keyLighting(for transport: Transport) -> KeyLightingMode {
        transport == .bluetooth ? bluetoothKeyLighting : usbKeyLighting
    }

    package mutating func setKeyLighting(_ mode: KeyLightingMode, for transport: Transport, layout: InputLayout?) {
        if mode != .off {
            guard let layout, !needsReview(for: layout) else { return }
            layoutRevision = layout.revision
        }
        if transport == .bluetooth { bluetoothKeyLighting = mode } else { usbKeyLighting = mode }
        if !hasLayerSettings { layoutRevision = nil }
    }

    package func glow(for transport: Transport) -> GlowMode {
        transport == .bluetooth ? bluetoothGlow : usbGlow
    }

    package mutating func setGlow(_ mode: GlowMode, for transport: Transport, layout: InputLayout?) {
        if mode != .device {
            guard let layout, !needsReview(for: layout) else { return }
            layoutRevision = layout.revision
        }
        if transport == .bluetooth { bluetoothGlow = mode } else { usbGlow = mode }
        if !hasLayerSettings { layoutRevision = nil }
    }

    func validate() throws {
        if hasLayerSettings {
            guard let layoutRevision, !layoutRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PadPreferenceStore.Problem.invalid("The layer settings require a saved Input layout revision.")
            }
        }

        try validateLinkOverrides()
        try validateBindings()
        var keys = Set<Int>()
        for pair in wideCaps {
            guard keys.insert(pair.first).inserted, keys.insert(pair.second).inserted else {
                throw PadPreferenceStore.Problem.invalid("A pad key belongs to more than one wide cap.")
            }
        }
    }
}

struct PadPreferenceDocument: Encodable {
    private static let version = 1

    private enum Field: String, CodingKey, CaseIterable {
        case version, wideCaps, followApplications, focusLinkedApplications, layoutRevision, bindings
        case legacyBindings = "rexBindings"
        case bluetoothGlow, usbGlow, bluetoothKeyLighting, usbKeyLighting, layerFocusDelay, linkOverrides
    }

    let preferences: PadPreferences

    init(_ preferences: PadPreferences) { self.preferences = preferences }

    static func decode(_ data: Data) throws -> PadPreferences {
        guard let json = String(data: data, encoding: .utf8) else {
            throw PadPreferenceStore.Problem.invalid("Save pad-layout.json as UTF-8 JSON.")
        }
        let document = try JSONDecoder().decode(Decoded.self, from: data)
        guard JSONField.count(inValidated: json) == document.fieldCount else {
            throw PadPreferenceStore.Problem.invalid("A JSON field appears more than once or is unsupported.")
        }
        return document.preferences
    }

    private struct Decoded: Decodable {
        let preferences: PadPreferences
        let fieldCount: Int

        init(from decoder: Decoder) throws {
            let allowed = Set(Field.allCases.map(\.stringValue))
            let keys = try decoder.container(keyedBy: JSONField.self).allKeys.map(\.stringValue)
            if let unknown = keys.sorted().first(where: { !allowed.contains($0) }) {
                throw PadPreferenceStore.Problem.invalid("The field “\(unknown)” is unsupported.")
            }
            let fields = try decoder.container(keyedBy: Field.self)
            let version = try fields.decode(Int.self, forKey: .version)
            guard version == PadPreferenceDocument.version else { throw PadPreferenceStore.Problem.unsupportedVersion(version) }

            var preferences = PadPreferences()
            preferences.wideCaps = try fields.decode([[Int]].self, forKey: .wideCaps).map { numbers in
                guard numbers.count == 2, let pair = KeyPair(numbers[0], numbers[1]) else {
                    throw PadPreferenceStore.Problem.invalid("Each wide cap must contain two adjacent pad keys.")
                }
                return pair
            }
            preferences.followApplications = try fields.decode(Bool.self, forKey: .followApplications)
            if fields.contains(.linkOverrides) {
                preferences.linkOverrides = try fields.decode([LayerAppOverride].self, forKey: .linkOverrides)
            }
            if fields.contains(.focusLinkedApplications) {
                preferences.focusLinkedApplications = try fields.decode(Bool.self, forKey: .focusLinkedApplications)
            }
            if fields.contains(.layerFocusDelay) {
                preferences.layerFocusDelay = try fields.decode(LayerFocusDelay.self, forKey: .layerFocusDelay)
            }
            preferences.layoutRevision = try fields.decodeIfPresent(String.self, forKey: .layoutRevision)
            if fields.contains(.bluetoothKeyLighting) {
                preferences.bluetoothKeyLighting = try fields.decode(KeyLightingMode.self, forKey: .bluetoothKeyLighting)
            }
            if fields.contains(.usbKeyLighting) {
                preferences.usbKeyLighting = try fields.decode(KeyLightingMode.self, forKey: .usbKeyLighting)
            }
            if fields.contains(.bluetoothGlow) { preferences.bluetoothGlow = try fields.decode(GlowMode.self, forKey: .bluetoothGlow) }
            if fields.contains(.usbGlow) { preferences.usbGlow = try fields.decode(GlowMode.self, forKey: .usbGlow) }
            if fields.contains(.legacyBindings) {
                guard !fields.contains(.bindings) else {
                    throw PadPreferenceStore.Problem.invalid("Only one binding list is allowed.")
                }
                preferences.bindings = try fields.decode([KeyBinding].self, forKey: .legacyBindings)
                guard preferences.bindings.allSatisfy(\.canUseOriginalFormat) else {
                    throw PadPreferenceStore.Problem.invalid("Unsupported destination in the original binding list.")
                }
            } else if fields.contains(.bindings) {
                preferences.bindings = try fields.decode([KeyBinding].self, forKey: .bindings)
            }
            try preferences.validate()
            self.preferences = preferences
            fieldCount = fields.allKeys.count + preferences.bindings.reduce(0) { $0 + $1.fieldCount }
                + preferences.linkOverrides.reduce(0) { $0 + $1.fieldCount }
        }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode(Self.version, forKey: .version)
        try fields.encode(preferences.wideCaps.map(\.numbers), forKey: .wideCaps)
        try fields.encode(preferences.followApplications, forKey: .followApplications)
        if preferences.focusLinkedApplications { try fields.encode(true, forKey: .focusLinkedApplications) }
        if preferences.layerFocusDelay != .standard {
            try fields.encode(preferences.layerFocusDelay, forKey: .layerFocusDelay)
        }
        if preferences.bluetoothKeyLighting != .off {
            try fields.encode(preferences.bluetoothKeyLighting, forKey: .bluetoothKeyLighting)
        }
        if preferences.usbKeyLighting != .off {
            try fields.encode(preferences.usbKeyLighting, forKey: .usbKeyLighting)
        }
        if preferences.bluetoothGlow != .device { try fields.encode(preferences.bluetoothGlow, forKey: .bluetoothGlow) }
        if preferences.usbGlow != .device { try fields.encode(preferences.usbGlow, forKey: .usbGlow) }
        try fields.encodeIfPresent(preferences.layoutRevision, forKey: .layoutRevision)
        if !preferences.linkOverrides.isEmpty { try fields.encode(preferences.linkOverrides, forKey: .linkOverrides) }
        if !preferences.bindings.isEmpty {
            let original = preferences.bindings.allSatisfy(\.canUseOriginalFormat)
            try fields.encode(preferences.bindings, forKey: original ? .legacyBindings : .bindings)
        }
    }
}

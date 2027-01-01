import Foundation
import PadFileCompatibility
import BeckonActions

/// The identity of a pin includes the layer, the physical switch group and the
/// reviewed layout. An Input action can be shared by multiple layers.
package struct KeyBinding: Codable, Equatable, Sendable, Identifiable {
    let profile: Int
    let layer: Int
    package let keys: [Int]
    let layoutRevision: String
    @StoredDestination package var target: ActionReference

    // The original schema contained only tap actions. A different trigger
    // must be explicit, even if a provider later changes its behavior.
    fileprivate let savedTrigger: BindingGesture?
    fileprivate var lighting: [String: BindingLight]?
    package var gesture: BindingGesture { savedTrigger ?? .tap }
    package var trigger: ActionTrigger { gesture.trigger }
    var canUseOriginalFormat: Bool { _target.usesOriginalFormat && savedTrigger == nil && lighting == nil }

    package func light(for event: BindingLight.Event) -> BindingLight? { lighting?[event.rawValue] }
    package var hasCustomLighting: Bool { lighting != nil }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case profile, layer, keys, layoutRevision, target, lighting
        case savedTrigger = "trigger"
    }

    var fieldCount: Int {
        let lights = lighting.map { $0.count * (1 + BindingLight.Field.allCases.count) } ?? -1
        return CodingKeys.allCases.count - (savedTrigger == nil ? 1 : 0) + _target.fieldCount + lights
    }

    package var id: PhysicalKey {
        PhysicalKey(position: LayerPosition(profile: profile, layer: layer), number: keys.first ?? 0)
    }

    package var keyLabel: String { Self.keyLabel(for: keys) }

    package static func keyLabel(for keys: [Int]) -> String {
        (keys.count == 1 ? "Key " : "Keys ") + keys.map(String.init).joined(separator: " + ")
    }

    func validate() throws {
        if let lighting {
            guard !lighting.isEmpty, lighting.allSatisfy({ event, light in
                BindingLight.Event(rawValue: event) != nil && light.valid
            }) else { throw PadPreferenceStore.Problem.invalid("Check the light settings for this key.") }
        }
        guard (0...Int(UInt16.max)).contains(profile), KeypadGeometry.liveLayers.contains(layer),
              layoutRevision.utf8.count == 64, layoutRevision.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }), _target.isValid, (1...2).contains(keys.count), keys.allSatisfy(KeypadGeometry.keyNumbers.contains)
        else { throw PadPreferenceStore.Problem.invalid("Check the layer, key and destination for each binding.") }
    }

    package func matches(_ layout: InputLayout) -> Bool {
        layoutRevision == layout.revision && keys.allSatisfy {
            layout[id.position]?.rehearsalEligibility(for: $0) == .eligible
        }
    }
}

extension PadPreferences {
    package func binding(for key: PhysicalKey) -> KeyBinding? {
        bindings.first { $0.id.position == key.position && $0.keys.contains(key.number) }
    }

    package var conflictingBinding: KeyBinding? {
        bindings.first { members(of: $0.id.number) != $0.keys }
    }

    package mutating func remove(_ pin: KeyBinding) {
        bindings.removeAll { $0 == pin }
    }

    /// Only this key on this layer changes. Editing a color cannot create
    /// a binding, modify another key with the same target, or enable a transport.
    @discardableResult
    package mutating func setLight(_ light: BindingLight?, for event: BindingLight.Event,
                                   on pin: KeyBinding, in layout: InputLayout) -> Bool {
        guard let index = bindings.firstIndex(of: pin), pin.matches(layout),
              members(of: pin.id.number) == pin.keys, light?.valid != false else { return false }
        var values = pin.lighting ?? [:]
        values[event.rawValue] = light
        bindings[index].lighting = values.isEmpty ? nil : values
        return true
    }

    @discardableResult
    package mutating func bind(_ choice: ActionChoice, to key: PhysicalKey, in layout: InputLayout,
                               gesture: BindingGesture? = nil) -> Bool {
        guard choice.disabledReason == nil else { return false }
        let existing = binding(for: key)
        let previous = existing?.trigger == choice.trigger ? existing?.gesture : nil
        let next = gesture ?? previous ?? BindingGesture(choice.trigger)
        guard next.trigger == choice.trigger else { return false }
        return bind(choice.id, to: key, in: layout, gesture: next)
    }

    @discardableResult
    package mutating func changeGesture(_ gesture: BindingGesture, for pin: KeyBinding, in layout: InputLayout) -> Bool {
        guard binding(for: pin.id) == pin, members(of: pin.id.number) == pin.keys,
              pin.matches(layout), gesture.trigger == pin.trigger else { return false }
        return bind(pin.target, to: pin.id, in: layout, gesture: gesture)
    }

    @discardableResult
    mutating func bind(_ target: ActionReference, to key: PhysicalKey, in layout: InputLayout,
                       trigger: ActionTrigger = .tap) -> Bool {
        bind(target, to: key, in: layout, gesture: BindingGesture(trigger))
    }

    private mutating func bind(_ target: ActionReference, to key: PhysicalKey, in layout: InputLayout,
                               gesture: BindingGesture) -> Bool {
        let numbers = members(of: key.number)
        let pin = KeyBinding(profile: key.position.profile, layer: key.position.layer, keys: numbers,
                             layoutRevision: layout.revision, target: target, savedTrigger: gesture == .tap ? nil : gesture,
                             lighting: binding(for: key)?.lighting)
        guard (try? pin.validate()) != nil, pin.matches(layout),
              !bindings.contains(where: { $0.id.position == key.position &&
                  $0.keys != numbers && $0.keys.contains(where: numbers.contains) }) else { return false }
        bindings.removeAll { $0.id == pin.id }
        bindings.append(pin)
        bindings.sort { ($0.profile, $0.layer, $0.id.number) < ($1.profile, $1.layer, $1.id.number) }
        return true
    }

    func validateBindings() throws {
        var bound = Set<PhysicalKey>()
        for pin in bindings {
            try pin.validate()
            guard bound.insert(pin.id).inserted else {
                throw PadPreferenceStore.Problem.invalid("Each key can only have one binding per layer.")
            }
        }
        guard conflictingBinding == nil else {
            throw PadPreferenceStore.Problem.invalid("Remove the affected binding before merging or splitting its key.")
        }
    }
}

import BeckonActions

/// A local draft copy carries references and trigger shapes. It never retains
/// an operation from discovery or makes a binding eligible to run.
package struct LayerBindingCopy {
    package struct Row: Identifiable {
        package enum Disposition: Equatable {
            case add
            case replace(KeyBinding)
            case skip(String)
        }

        package let pin: KeyBinding
        package let disposition: Disposition
        let choice: ActionChoice?
        package var id: PhysicalKey { pin.id }

        package var canCopy: Bool {
            switch disposition {
            case .add, .replace: true
            case .skip: false
            }
        }
    }

    package let rows: [Row]
    private let original: PadPreferences
    private let layoutRevision: String
    private let destination: LayerPosition

    package init(source: LayerPosition, destination: LayerPosition, layout: InputLayout,
                 preferences: PadPreferences, groups: [ActionGroup]) {
        original = preferences
        layoutRevision = layout.revision
        self.destination = destination
        guard source != destination, layout[source] != nil, let destinationLayer = layout[destination],
              KeypadGeometry.liveLayers.contains(source.layer), KeypadGeometry.liveLayers.contains(destination.layer) else {
            rows = []
            return
        }

        let choices = Dictionary(grouping: groups.flatMap(\.options), by: \.id)
        let destinationPins = preferences.bindings.filter { $0.id.position == destination }
        rows = preferences.bindings.filter { $0.id.position == source }.map { pin in
            let matches = choices[pin.target] ?? []
            let choice = matches.count == 1 ? matches.first : nil
            let disposition = Self.disposition(pin, choice: choice, destinationLayer: destinationLayer,
                                               destinationPins: destinationPins, layout: layout, preferences: preferences)
            return Row(pin: pin, disposition: disposition, choice: choice)
        }
    }

    package func applying(_ selection: Set<PhysicalKey>, replaceExisting: Bool, layout: InputLayout,
                          to preferences: PadPreferences) -> PadPreferences? {
        guard preferences == original, layout.revision == layoutRevision else { return nil }
        let eligible = rows.filter { selection.contains($0.id) && $0.canCopy }
        guard !eligible.isEmpty else { return nil }
        var draft = preferences
        for row in eligible {
            if case .replace = row.disposition, !replaceExisting { return nil }
            let destinationKey = PhysicalKey(position: destination, number: row.id.number)
            guard let choice = row.choice, draft.bind(choice, to: destinationKey, in: layout, gesture: row.pin.gesture) else { return nil }
        }
        return draft
    }

    private static func disposition(_ pin: KeyBinding, choice: ActionChoice?, destinationLayer: PadLayer,
                                    destinationPins: [KeyBinding], layout: InputLayout,
                                    preferences: PadPreferences) -> Row.Disposition {
        guard pin.keys == preferences.members(of: pin.id.number) else {
            return .skip("The source binding uses a different key group. Review its cap layout.")
        }
        guard pin.matches(layout) else { return .skip("Review the source binding against Input’s current layout.") }
        guard let choice else { return .skip("This action is unavailable on this Mac.") }
        guard choice.trigger == pin.trigger else { return .skip("The available action uses a different gesture.") }
        if let reason = choice.disabledReason {
            return .skip(reason.isEmpty ? "This action is unavailable on this Mac." : reason)
        }
        guard destinationLayer.rehearsalEligibility(for: pin.id.number, cap: preferences.cap(at: pin.id.number)) == .eligible else {
            return .skip("A destination key has no independent API signal.")
        }

        let overlaps = destinationPins.filter { $0.keys.contains(where: pin.keys.contains) }
        guard let previous = overlaps.first else { return .add }
        guard overlaps.count == 1, previous.keys == pin.keys else {
            return .skip("A different destination key group overlaps this binding. Resolve the cap layout first.")
        }
        if previous.target == pin.target && previous.gesture == pin.gesture && previous.matches(layout) {
            return .skip("This action is already assigned to these keys.")
        }
        return .replace(previous)
    }
}

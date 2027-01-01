import BeckonActions
import CreatorMicroMonitor

/// Suggestions are made from the current saved key faces and locally discovered
/// actions. A recipe has no special role after it has been added to the draft.
struct LayerSetup {
    enum AgentSource {
        case automatic
        case selected(ActionID?)
    }

    struct Suggestion: Identifiable {
        let id: PhysicalKey
        let keys: [Int]
        let choice: ActionChoice

        var label: String { KeyBinding.keyLabel(for: keys) }
    }

    let suggestions: [Suggestion]
    let skipped: Int
    let micUnavailable: String?
    private(set) var dictation: ActionDescriptor?
    private(set) var micSetup: ActionSetup?
    private(set) var agentSources = [ActionGroup]()
    private(set) var selectedSource: ActionID?
    private(set) var agentUnavailable: String?
    let position: LayerPosition
    let original: PadPreferences
    let revision: String

    init(layout: InputLayout, position: LayerPosition, preferences: PadPreferences, groups: [ActionGroup],
         source: AgentSource = .automatic) {
        self.position = position
        original = preferences
        revision = layout.revision
        let pins = preferences.bindings.filter { $0.id.position == position }
        skipped = pins.count
        guard let layer = layout[position], position.bindingRestriction == nil,
              preferences.conflictingBinding == nil else {
            suggestions = []
            micUnavailable = nil
            return
        }

        let faces = ControlLayoutPresentation(layer: layer, caps: preferences.caps).faces
        let open = faces.filter { face in
            guard let key = face.id.key(on: position), face.eligibility == .eligible else { return false }
            return preferences.binding(for: key) == nil
        }
        let mics = open.filter(\.isDictationFace)
        let dictationGroups = groups.filter { $0.descriptor.role == .dictation }
        let voice = dictationGroups.count == 1 ? dictationGroups.first : nil
        let shortcutSetup = groups.first(where: {
            $0.descriptor.role == .general && $0.descriptor.trigger == .hold && $0.descriptor.setup.usesKeystrokes
        })?.descriptor.setup
        dictation = voice?.descriptor
        var offers = [Suggestion]()
        let assigned = Set(pins.map(\.target))
        if (voice == nil && shortcutSetup == nil) || assigned.contains(where: { $0.action == voice?.id }) {
            micUnavailable = nil
        } else if faces.filter({ $0.isDictationFace && $0.pair == nil }).count > 1 {
            micUnavailable = "For a wide mic, merge its keys in Device → Keycaps. For separate keys, assign dictation individually."
        } else if let mic = mics.first, let physical = mic.id.key(on: position) {
            if let voice {
                let options = voice.options.filter { $0.trigger == .hold }
                if voice.descriptor.setup.usesKeystrokes && options.allSatisfy({ $0.disabledReason != nil }) {
                    micSetup = voice.descriptor.setup
                }
                if options.count == 1, let choice = options.first {
                    micUnavailable = choice.disabledReason
                    if choice.disabledReason == nil {
                        offers.append(Suggestion(id: physical, keys: preferences.members(of: physical.number), choice: choice))
                    }
                } else {
                    micUnavailable = options.isEmpty ? voice.emptyMessage : "Choose a dictation shortcut on the mic key."
                }
            } else {
                micSetup = shortcutSetup
                micUnavailable = "To use the mic, select its key on the pad preview and record a global shortcut."
            }
        } else {
            micUnavailable = "No free mic key with unique signals. You can assign dictation to another compatible key."
        }

        let agents = groups.filter { $0.descriptor.isAgentTap }
        agentSources = agents
        let pinnedSources = agents.filter { group in assigned.contains { $0.action == group.id } }
        let selectedGroup = switch source {
        case .automatic: agents.count == 1 ? agents.first : (pinnedSources.count == 1 ? pinnedSources.first : nil)
        case .selected(let id): agents.first { $0.id == id }
        }
        if let selectedGroup {
            selectedSource = selectedGroup.id
            let candidates = selectedGroup.options.filter { $0.trigger == .tap && !assigned.contains($0.id) }
            let available = selectedGroup.availableAgents.filter { !assigned.contains($0.id) }
            if selectedGroup.options.isEmpty {
                agentUnavailable = selectedGroup.emptyMessage
            } else if available.isEmpty {
                agentUnavailable = candidates.compactMap(\.disabledReason).first
            }
            let freeAgentKeys = Self.freeAgentKeys(on: position, in: layout, preferences: preferences)
            for (key, option) in zip(freeAgentKeys, available) {
                offers.append(Suggestion(id: key, keys: [key.number], choice: option))
            }
        }
        suggestions = offers
    }

    /// Automatic placement leaves mic faces available for dictation. Explicit
    /// requests may target any eligible single switch in the agent row range.
    static func freeAgentKeys(on position: LayerPosition, in layout: InputLayout,
                              preferences: PadPreferences) -> [PhysicalKey] {
        guard let layer = layout[position], preferences.conflictingBinding == nil else { return [] }
        return KeypadGeometry.agentKeys.compactMap { number in
            let key = PhysicalKey(position: position, number: number)
            guard layout.agentSlot(for: key, preferences: preferences) == .free,
                  !ControlPresentation(.key(number), layer: layer).isDictationFace else { return nil }
            return key
        }
    }

    /// Lights are transport preferences shared by all layers. Never silently
    /// replace an existing choice of brightness, ring effect or richer feedback.
    func applying(_ selected: Set<PhysicalKey>, lightKeys: Bool, in layout: InputLayout,
                  to value: PadPreferences) -> PadPreferences? {
        guard value == original, revision == layout.revision, position.bindingRestriction == nil,
              selected.isSubset(of: Set(suggestions.map(\.id))), value.conflictingBinding == nil else { return nil }
        var draft = value
        for suggestion in suggestions where selected.contains(suggestion.id) {
            guard draft.binding(for: suggestion.id) == nil,
                  draft.bind(suggestion.choice, to: suggestion.id, in: layout) else { return nil }
        }
        if lightKeys {
            guard !draft.needsReview(for: layout) else { return nil }
            for transport: Transport in [.bluetooth, .usb] where draft.keyLighting(for: transport) == .off {
                draft.setKeyLighting(.presses, for: transport, layout: layout)
            }
        }
        return draft == value ? nil : draft
    }
}

extension ControlPresentation {
    var isDictationFace: Bool {
        !members.isEmpty && members.allSatisfy { $0.face.symbol?.hasPrefix("mic") == true }
    }
}

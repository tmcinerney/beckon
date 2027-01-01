import BeckonActions
import Foundation

/// A request from the editor or command client. It contains stable
/// identifiers only. Current names and eligibility come from local discovery.
package struct BindingProposal: Sendable {
    package enum Problem: LocalizedError, Equatable {
        case invalidDocument, unsupportedVersion, invalidDestination, wrongLayer, unavailableKey
        case occupiedKey, unavailableAction, staleReview

        package var errorDescription: String? {
            switch self {
            case .invalidDocument: "Paste a single valid Beckon binding request as JSON."
            case .unsupportedVersion: "This version of Beckon can’t read the binding request version."
            case .invalidDestination: "Use an explicit profile, layer, key from 1 to 6 and exact agent ID."
            case .wrongLayer: "Open the profile and layer named in the binding request."
            case .unavailableKey: "The requested key needs its own available API signal."
            case .occupiedKey: "This key already has a different binding."
            case .unavailableAction: "The exact agent is unavailable. Check the integration and refresh its agents."
            case .staleReview: "The layer, bindings or agent changed. Review the request again."
            }
        }
    }

    package let key: PhysicalKey
    package let target: ActionReference

    package struct Review: Sendable {
        package let key: PhysicalKey
        package let source: String
        package let title: String
        package let detail: String
        package let profileName: String
        package let layerName: String
        package let alreadyAssigned: Bool

        fileprivate let proposal: BindingProposal
        fileprivate let initialPreferences: PadPreferences
        fileprivate let revision: String
        fileprivate let choice: ActionChoice

        /// Pasted requests show a human a title before applying. Automation
        /// pins an exact reference and can tolerate renames during discovery.
        package enum Match { case displayedChoice, identity }

        /// Recheck the reviewed conditions after the app has refreshed discovery.
        /// The returned value is an ordinary settings draft.
        package func applying(on position: LayerPosition, layout: InputLayout, to preferences: PadPreferences,
                              groups: [ActionGroup], matching: Match = .displayedChoice) throws -> PadPreferences {
            guard position == key.position, layout.revision == revision,
                  preferences == initialPreferences else { throw Problem.staleReview }
            let current = try proposal.review(on: position, layout: layout, preferences: preferences, groups: groups)
            guard matching == .identity || (current.title == title && current.detail == detail && current.source == source)
            else { throw Problem.staleReview }
            if alreadyAssigned { return preferences }
            var draft = preferences
            guard draft.bind(current.choice, to: key, in: layout, gesture: .tap) else { throw Problem.staleReview }
            return draft
        }
    }

    private struct Document: Decodable {
        enum CodingKeys: String, CodingKey, CaseIterable { case version, profile, layer, slot, target }
        let version: Int
        let profile: Int
        let layer: Int
        let slot: Int
        let target: ActionReference
    }

    package init(key: PhysicalKey, target: ActionReference) throws {
        guard (0...Int(UInt16.max)).contains(key.position.profile),
              KeypadGeometry.liveLayers.contains(key.position.layer),
              KeypadGeometry.agentKeys.contains(key.number), target.isValidAgentTarget else { throw Problem.invalidDestination }
        self.key = key
        self.target = target
    }

    package init(data: Data) throws {
        guard data.count <= 8 * 1024, let json = String(data: data, encoding: .utf8),
              let document = try? JSONDecoder().decode(Document.self, from: data),
              JSONField.count(inValidated: json) == Document.CodingKeys.allCases.count + document.target.fieldCount
        else { throw Problem.invalidDocument }
        guard document.version == 1 else { throw Problem.unsupportedVersion }
        try self.init(key: PhysicalKey(position: .init(profile: document.profile, layer: document.layer),
                                       number: document.slot), target: document.target)
    }

    package func review(on position: LayerPosition, layout: InputLayout, preferences: PadPreferences,
                        groups: [ActionGroup]) throws -> Review {
        guard key.position == position, let layer = layout[position] else { throw Problem.wrongLayer }
        let alreadyAssigned: Bool
        switch layout.agentSlot(for: key, preferences: preferences) {
        case .unavailable, .merged: throw Problem.unavailableKey
        case .free: alreadyAssigned = false
        case .assigned(let pin):
            guard pin.target == target, pin.trigger == .tap else { throw Problem.occupiedKey }
            guard pin.matches(layout) else { throw Problem.staleReview }
            alreadyAssigned = true
        }
        guard preferences.conflictingBinding == nil else { throw Problem.staleReview }

        let matchingGroups = groups.filter { $0.id == target.action }
        guard matchingGroups.count == 1, let group = matchingGroups.first,
              group.descriptor.isAgentTap
        else { throw Problem.unavailableAction }
        let matchingChoices = group.availableAgents.filter { $0.id == target }
        guard matchingChoices.count == 1, let choice = matchingChoices.first else { throw Problem.unavailableAction }

        let title = choice.displayTitle ?? (choice.detail.isEmpty ? group.name : choice.detail)
        return Review(key: key, source: group.name, title: title, detail: choice.detail,
                      profileName: layer.profile, layerName: layer.name, alreadyAssigned: alreadyAssigned,
                      proposal: self, initialPreferences: preferences, revision: layout.revision, choice: choice)
    }
}

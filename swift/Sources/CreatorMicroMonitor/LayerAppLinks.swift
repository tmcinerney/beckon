import AppActivation
import BeckonActions
import Foundation

/// An override is local to one layer. Absence inherits Input's saved link,
/// and an explicit entry without an application disables it.
struct LayerAppOverride: Codable, Equatable, Sendable {
    let profile: Int
    let layer: Int
    let application: ActionReference?

    var position: LayerPosition { .init(profile: profile, layer: layer) }
    var fieldCount: Int { 2 + (application.map { 1 + $0.fieldCount } ?? 0) }
}

package enum AppLinkChoice: Hashable, Sendable {
    case input, unlinked, app(ActionReference)
}

extension PadPreferences {
    package var hasCustomLinks: Bool { !linkOverrides.isEmpty }

    package func hasSameLinks(as saved: Self) -> Bool { linkOverrides == saved.linkOverrides }

    package func appChoice(at position: LayerPosition) -> AppLinkChoice {
        guard let local = linkOverrides.first(where: { $0.position == position }) else { return .input }
        return local.application.map(AppLinkChoice.app) ?? .unlinked
    }

    @discardableResult
    package mutating func setApp(_ choice: AppLinkChoice, at position: LayerPosition, in layout: InputLayout) -> Bool {
        guard layout[position] != nil, KeypadGeometry.liveLayers.contains(position.layer),
              !needsReview(for: layout) else { return false }
        var next = linkOverrides.filter { $0.position != position }
        if choice != .input {
            let target: ActionReference?
            if case .app(let app) = choice {
                guard FocusAppActions.displayName(for: app, excluding: Bundle.main.bundleIdentifier) != nil else {
                    return false
                }
                target = app
            } else {
                target = nil
            }
            next.append(.init(profile: position.profile, layer: position.layer, application: target))
        }
        linkOverrides = next.sorted { ($0.profile, $0.layer) < ($1.profile, $1.layer) }
        layoutRevision = hasLayerSettings ? layout.revision : nil
        return true
    }

    package mutating func useInputLinks() {
        linkOverrides.removeAll()
        if !hasLayerSettings { layoutRevision = nil }
    }

    func validateLinkOverrides() throws {
        var seen = Set<LayerPosition>()
        for local in linkOverrides {
            guard (0...Int(UInt16.max)).contains(local.profile), KeypadGeometry.liveLayers.contains(local.layer),
                  seen.insert(local.position).inserted else {
                throw PadPreferenceStore.Problem.invalid("Each live layer can have only one local app link.")
            }
            if let app = local.application, FocusAppActions.displayName(for: app, excluding: Bundle.main.bundleIdentifier) == nil {
                throw PadPreferenceStore.Problem.invalid("Choose a running app for this layer.")
            }
        }
    }
}

/// Both directions and the review UI use this same per-profile resolution.
/// An overlapping saved path or wildcard disables both sides of the conflict.
package struct LayerAppLinks {
    private var apps = [LayerPosition: LinkedApplication]()
    package private(set) var conflicts = Set<LayerPosition>()

    package init(_ layout: InputLayout, profile: Int, preferences: PadPreferences) {
        guard layout.profiles.indices.contains(profile), !preferences.needsReview(for: layout) else { return }
        for number in KeypadGeometry.liveLayers {
            let position = LayerPosition(profile: profile, layer: number)
            guard layout[position] != nil else { continue }
            switch preferences.appChoice(at: position) {
            case .input:
                apps[position] = layout.linkedApplication(at: position)
            case .app(let target):
                guard let name = FocusAppActions.displayName(for: target, excluding: Bundle.main.bundleIdentifier),
                      let bundleID = target.parameters["bundleID"], let path = target.parameters["path"] else { continue }
                apps[position] = LinkedApplication(name: name, bundleID: bundleID, path: path)
            case .unlinked:
                continue
            }
        }
        for (id, app) in apps {
            for (otherID, other) in apps where otherID != id && app.bundleID == other.bundleID {
                if app.path == nil || other.path == nil || app.path == other.path {
                    conflicts.insert(id)
                    conflicts.insert(otherID)
                }
            }
        }
        for id in conflicts { apps[id] = nil }
    }

    func layer(for identity: FocusIdentity) -> LayerPosition? {
        apps.first { _, app in
            app.bundleID == identity.bundleID && (app.path == nil || app.path == identity.path)
        }?.key
    }

    func app(at position: LayerPosition) -> LinkedApplication? { apps[position] }
    package func name(at position: LayerPosition) -> String? { apps[position]?.name }
}

import AppActivation
import BeckonActions
import Foundation

/// Local opt-ins never travel with a layout, an imported backup, or a layer link.
package struct IntegrationSettings: Equatable, Codable, Sendable {
    private var revisions: [String: UInt] = [:]
    package private(set) var presets = [ShortcutPreset]()
    package init() {}

    package func includes(_ entry: Integration) -> Bool { revisions[entry.id.rawValue] == entry.revision }

    fileprivate func hasSelection(outside bundled: [Integration]) -> Bool {
        let known = Set(bundled.map(\.id.rawValue) + presets.map(\.id.rawValue))
        return revisions.keys.contains { !known.contains($0) }
    }

    package mutating func set(_ entry: Integration, enabled: Bool) {
        revisions[entry.id.rawValue] = enabled ? entry.revision : nil
    }

    package mutating func add(_ preset: ShortcutPreset) throws {
        guard preset.isValid, presets.count < 32, !presets.contains(where: { $0.id == preset.id }) else {
            throw IntegrationError.invalidPreset
        }
        presets.append(preset)
        set(preset.integration, enabled: true)
    }

    package mutating func remove(_ preset: ShortcutPreset) {
        presets.removeAll { $0.id == preset.id }
        set(preset.integration, enabled: false)
    }

    var isValid: Bool {
        presets.count <= 32 && Set(presets.map(\.id)).count == presets.count && presets.allSatisfy(\.isValid)
            && revisions.count <= 256 && revisions.keys.allSatisfy { ActionID(rawValue: $0) != nil }
    }
}

package enum IntegrationError: LocalizedError {
    case invalidPreset, conflict, changed, unavailable

    package var errorDescription: String? {
        switch self {
        case .invalidPreset: "Check the preset ID. You can keep up to 32 distinct shortcut presets."
        case .conflict: "Two integrations claim the same action. Remove the conflicting preset."
        case .changed: "Integration settings changed. Reopen Settings to review them."
        case .unavailable: "Couldn’t save integrations on this Mac. Bindings remain paused."
        }
    }
}

@MainActor
final class LocalIntegrations {
    private static let key = "enabledIntegrations.v1"
    private let defaults: UserDefaults?
    private let native: [any ActionProvider]
    private let bundled: [Integration]
    let discover: @MainActor () async -> [Integration]
    var additional: [Integration] = []
    var lookup: UUID?
    private(set) var selection = IntegrationSettings()

    var hasAdditionalSelection: Bool { selection.hasSelection(outside: bundled) }

    init(native: [any ActionProvider], bundled: [Integration], defaults: UserDefaults?,
         discover: @escaping @MainActor () async -> [Integration] = { [] }) {
        self.native = native
        self.bundled = bundled
        self.discover = discover
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.key), data.count <= 600_000,
           let value = try? JSONDecoder().decode(IntegrationSettings.self, from: data), value.isValid {
            selection = value
        }
    }

    func registry(_ draft: IntegrationSettings) -> IntegrationRegistry {
        IntegrationRegistry(native: native, optional: bundled + additional + draft.presets.map(\.integration))
    }

    func library(_ draft: IntegrationSettings) -> ActionLibrary {
        let registry = registry(draft)
        let enabled = Set(registry.integrations.filter(draft.includes).map(\.id))
        return registry.library(enabling: enabled)
    }

    func save(_ value: IntegrationSettings) throws {
        guard value.isValid else { throw IntegrationError.invalidPreset }
        guard registry(value).conflicts.isEmpty else { throw IntegrationError.conflict }
        if let defaults {
            let data = try JSONEncoder().encode(value)
            guard data.count <= 600_000 else { throw IntegrationError.invalidPreset }
            defaults.set(data, forKey: Self.key)
            guard defaults.data(forKey: Self.key) == data else { throw IntegrationError.unavailable }
        }
        selection = value
    }
}

/// The editor can get names and choices. It cannot execute a discovered operation.
@MainActor
package struct BindingPicker {
    let library: ActionLibrary
    package func descriptor(for target: ActionReference) -> ActionDescriptor? { library.descriptor(for: target) }
    package func title(for target: ActionReference) -> String { library.title(for: target) }
    package func trigger(for target: ActionReference) -> ActionTrigger? { library.trigger(for: target) }
    package func discover(resolving pins: [KeyBinding]) async throws -> [ActionGroup] {
        try await library.discover(resolving: Set(pins.map(\.target))).groups
    }
    package func discover(resolving proposal: BindingProposal) async throws -> [ActionGroup] {
        try await library.discover(only: [proposal.target.action], resolving: [proposal.target]).groups
    }
}

extension PadMonitor {
    package var integrationSettings: IntegrationSettings { integrations.selection }

    /// Only enumerate local registrations while action dispatch is suspended.
    /// A late reply must never replace the library after Save, Cancel or another lookup.
    package func refreshIntegrations() async {
        guard editing || settingsBusy else { return }
        let token = UUID()
        let expected = integrationSettings
        integrations.lookup = token
        let entries = await integrations.discover()
        guard !Task.isCancelled, integrations.lookup == token, editing || settingsBusy,
              expected == integrationSettings else { return }
        objectWillChange.send()
        integrations.additional = entries
        bindings.replaceLibrary(integrations.library(expected))
    }

    package func registry(for draft: IntegrationSettings) -> IntegrationRegistry {
        integrations.registry(draft)
    }

    package func picker(for draft: IntegrationSettings) -> BindingPicker {
        draft == integrationSettings ? bindings.picker : BindingPicker(library: integrations.library(draft))
    }

    /// Only the Settings save path can change the active library. Opening the
    /// editor has already released any held output and suspended status checks.
    package func saveIntegrations(_ value: IntegrationSettings, replacing original: IntegrationSettings) throws {
        guard editing, !settingsBusy, original == integrationSettings else { throw IntegrationError.changed }
        guard value != original else { return }
        recovery.setApproval(nil)
        guard !recovery.remembered else { throw IntegrationError.unavailable }
        try integrations.save(value)
        bindings.replaceLibrary(integrations.library(value))
    }
}

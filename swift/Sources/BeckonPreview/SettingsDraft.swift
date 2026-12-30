import CreatorMicroMonitor
import Foundation

extension SettingsSaveDecision.Outcome {
    var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }
}

struct SettingsDraft {
    let original: PadPreferences
    let revision: UInt64
    let originalIntegrations: IntegrationSettings
    var value: PadPreferences
    var integrations: IntegrationSettings
    var review: MappingReview?

    init(_ preferences: PadPreferences, revision: UInt64, integrations: IntegrationSettings = .init()) {
        original = preferences
        value = preferences
        self.revision = revision
        originalIntegrations = integrations
        self.integrations = integrations
    }

    var changedPreferences: Bool { value != original }
    var changedIntegrations: Bool { integrations != originalIntegrations }
    var includesFileReview: Bool { changedPreferences || review != nil }
    var isDirty: Bool { includesFileReview || changedIntegrations }

    @MainActor
    func saveDecision(_ monitor: PadMonitor) -> SettingsSaveDecision.Outcome {
        let decision = monitor.settingsSaveDecision(value, revision: revision, confirming: review)
        // Machine-local changes don't write the layout, even for a managed dotfile.
        guard changedIntegrations, !includesFileReview else { return decision.outcome }
        switch decision.outcome {
        case .blocked(.unchanged), .blocked(.managed), .blocked(.layoutChanged), .blocked(.offline):
            if monitor.session.keyHeld { return .blocked(.keyHeld) }
            if case .changing = monitor.session.control { return .blocked(.changingLayer) }
            return .write
        default: return decision.outcome
        }
    }

    @MainActor
    func integrationProblem(_ monitor: PadMonitor) -> String? {
        guard changedIntegrations else { return nil }
        if originalIntegrations != monitor.integrationSettings { return IntegrationError.changed.localizedDescription }
        if !monitor.registry(for: integrations).conflicts.isEmpty { return IntegrationError.conflict.localizedDescription }
        return nil
    }

    mutating func revert() {
        value = original
        integrations = originalIntegrations
        review = nil
    }
}

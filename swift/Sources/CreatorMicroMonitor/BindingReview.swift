import Foundation
import BeckonActions

/// Captures the exact options shown for one connection, without re-resolving
/// volatile client or pane identities when the user presses a key.
package struct BindingReview: Sendable {
    package struct Row: Identifiable, Sendable {
        package let pin: KeyBinding
        package let layer: String
        package let title: String
        package let providerName: String
        let operation: AvailableAction?
        package var option: ActionChoice? { operation?.choice }
        package var id: PhysicalKey { pin.id }
    }

    package let rows: [Row]
    package let disclosures: [String]
    package let unavailable: [String]
    package let mapping: MappingReview
    let epoch: UUID
    let receipt: LocalApproval?
    package var canRemember: Bool { receipt != nil && count > 0 && count == rows.count }
    package var count: Int { rows.count { $0.option != nil } }
}

extension PadMonitor {
    package var profileBindings: [KeyBinding] {
        guard let profile = session.active?.profile else { return [] }
        return preferences.bindings.filter { $0.id.position.profile == profile }
    }

    package var canReviewBindings: Bool {
        acceptsLiveActions && !bindings.enabled &&
        settingsError == nil && settingsRevision != nil && mappingReview != nil && !profileBindings.isEmpty
    }

    package func beginBindingReview() {
        recovery.setReviewing(true)
        bindings.pause()
    }

    package func endBindingReview() {
        recovery.setReviewing(false)
    }

    package func prepareBindings() async throws -> BindingReview {
        guard canReviewBindings, let mapping = mappingReview else { throw ReviewError.expired }
        recovery.cancel()
        let epoch = bindings.epoch
        let receipt = await recovery.receipt(on: self, for: mapping)
        guard !Task.isCancelled, mapping == mappingReview, epoch == bindings.epoch else { throw ReviewError.expired }
        return try await resolveBindings(receipt: receipt)
    }

    func resolveBindings(receipt: LocalApproval?) async throws -> BindingReview {
        guard canReviewBindings, let mapping = mappingReview,
              let layout = session.layout else { throw ReviewError.expired }
        let epoch = bindings.epoch
        let library = bindings.library
        let catalog = try await library.discover(only: Set(profileBindings.map { $0.target.action }),
                                                 resolving: Set(profileBindings.map(\.target)))
        try Task.checkCancellation()
        guard canReviewBindings, mapping == mappingReview, epoch == bindings.epoch else { throw ReviewError.expired }
        let rows = profileBindings.map { pin in
            let layer = layout[pin.id.position]?.name ?? "Unavailable"
            let action = catalog.operations[pin.target]
            let compatible = pin.matches(layout) && action?.choice.trigger == pin.trigger
            return BindingReview.Row(pin: pin, layer: layer, title: action?.choice.displayTitle ?? library.title(for: pin.target),
                                     providerName: library.name(for: pin.target),
                                     operation: compatible ? action : nil)
        }
        let resolved = Set(rows.compactMap { $0.option?.id.action })
        let disclosures = catalog.groups.filter { resolved.contains($0.id) }.map(\.disclosure)
        let requested = Set(profileBindings.map(\.target))
        let unavailable = catalog.groups.flatMap { group -> [String] in
            if group.options.isEmpty { return group.emptyMessage.isEmpty ? [] : [group.emptyMessage] }
            return group.options.filter { requested.contains($0.id) }.compactMap(\.disabledReason)
        }
        return BindingReview(rows: rows, disclosures: disclosures, unavailable: unavailable,
                             mapping: mapping, epoch: epoch, receipt: receipt)
    }

    package func canEnable(_ review: BindingReview) -> Bool {
        canReviewBindings && review.epoch == bindings.epoch && review.mapping == mappingReview &&
            review.count > 0 && review.rows.map(\.pin) == profileBindings
    }

    @discardableResult
    package func enableBindings(_ review: BindingReview, includeLayerSettings: Bool = false,
                                remember: Bool = false) async -> Bool {
        guard canEnable(review), !includeLayerSettings || !needsReview else { return false }
        if remember {
            guard review.canRemember, !preferences.hasActiveLayerSettings || mappingConfirmed || includeLayerSettings,
                  let receipt = review.receipt, await recovery.receipt(on: self, for: review.mapping) == receipt
            else { return false }
        }
        guard await permitsLiveAction(review.mapping), canEnable(review), !Task.isCancelled else { return false }
        if includeLayerSettings, preferences.hasActiveLayerSettings, !confirmMapping(review.mapping) { return false }
        recovery.setApproval(remember ? review.receipt : nil)
        bindings.enable(review)
        return bindings.enabled
    }

    private enum ReviewError: LocalizedError {
        case expired
        var errorDescription: String? { "The layer or settings changed. Release all keys and check the setup again." }
    }
}

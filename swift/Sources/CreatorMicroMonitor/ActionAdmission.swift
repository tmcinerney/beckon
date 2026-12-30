struct LiveActionCheck: Equatable, Sendable {
    let connection: UInt64
    let position: LayerPosition
    let revision: String
    var heldRoutes: Set<String> = []

    /// A tap and an app activation require a quiet pad. A held output must
    /// still have a contact from this cap and no contact from another one.
    func permits(contacts: Set<String>) -> Bool {
        heldRoutes.isEmpty ? contacts.isEmpty : !contacts.isEmpty && contacts.isSubset(of: heldRoutes)
    }
}

/// One pending hold may survive contact changes within its own wide cap.
/// A gap with both sides up or even a transient foreign contact breaks continuity.
/// Repeating an edge while the files are being checked is ambiguous.
/// Decline a new output even for a short bounce during that check.
/// Quiet-pad actions and layer switches always require an unchanged sequence.
struct ActionContinuity {
    private(set) var sequence: UInt64 = 0
    private var pending: (sequence: UInt64, request: LiveActionCheck, contacts: Set<String>)?

    mutating func begin(_ request: LiveActionCheck, contacts: Set<String>) {
        pending = request.heldRoutes.isEmpty ? nil : (sequence, request, contacts)
    }

    mutating func input(_ event: PadEvent, contacts: Set<String>) {
        sequence += 1
        guard let pending else { return }
        guard case .edge(let route, _) = event, pending.request.heldRoutes.contains(route),
              contacts != pending.contacts, pending.request.permits(contacts: contacts) else {
            self.pending = nil
            return
        }
        self.pending?.contacts = contacts
    }

    func permits(_ check: LayoutCheck) -> Bool {
        if check.generation == sequence { return true }
        guard let pending else { return false }
        return pending.sequence == check.generation && check.action == pending.request
    }
}

/// An acknowledgement applies to the profile and device shown at the time.
package struct MappingReview: Equatable, Sendable {
    package let position: LayerPosition
    package let revision: String
    fileprivate let generation: UInt64
    fileprivate let settingsRevision: UInt64?
}

extension PadMonitor {
    var live: Bool { !editing && !openingSettings && !browsing && !settingsBusy }
    var acceptsLiveActions: Bool { live && testKey == nil }

    /// The pad supplies a position, not a complete keymap. A saved opt-in alone
    /// cannot vouch for the layout on a newly attached device.
    package var mappingReview: MappingReview? {
        settingsBusy ? nil : currentMapping(at: settingsRevision)
    }

    func mappingForAction(holding key: PhysicalKey?) -> MappingReview? {
        guard acceptsLiveActions else { return nil }
        return currentMapping(at: settingsRevision, holding: key)
    }

    func currentMapping(at revision: UInt64?, holding key: PhysicalKey? = nil) -> MappingReview? {
        let correctContact = key.map { session.keyHeld && session.exclusivelyHolds($0) } ?? !session.keyHeld
        guard session.link == .connected, session.control == .ready, correctContact,
              !session.capAttributionSuspended,
              let active = session.active, (browsedPosition ?? active).profile == active.profile,
              let layout = session.layout, layout[active] != nil else { return nil }
        return MappingReview(position: active, revision: layout.revision, generation: connectionGeneration,
                             settingsRevision: revision)
    }

    package var canConfirmMapping: Bool { mappingReview != nil }

    package var following: Bool { preferences.followApplications && appLinksReady }

    package var appLinksReady: Bool { preferences.hasAppLinks && layerActionsReady }

    package var layerActionsReady: Bool {
        mappingConfirmed && preferences.hasActiveLayerSettings && settingsError == nil && !needsReview &&
        session.link == .connected && session.active != nil && session.control == .ready &&
        acceptsLiveActions
    }

    package func canTest(_ key: PhysicalKey) -> Bool {
        guard session.canSelectLayer, session.control == .ready, session.active == key.position,
              live, let layer = session.layout?[key.position] else { return false }
        return layer.rehearsalEligibility(for: key.number, cap: preferences.cap(at: key.number)) == .eligible
    }

    /// A queued disconnect or layout change may still be in transit to the
    /// window. Ask the device queue to recheck after reading both files.
    func permitsLiveAction(_ mapping: MappingReview, holding key: PhysicalKey? = nil) async -> Bool {
        guard !Task.isCancelled, mappingForAction(holding: key) == mapping, let snapshot,
              let connection = session.connectionToken, let source = listener.source else { return false }
        var check = LiveActionCheck(connection: connection, position: mapping.position, revision: mapping.revision)
        if let key {
            guard let layer = session.layout?[key.position],
                  let pin = preferences.binding(for: key), pin.id == key, key.position == mapping.position else {
                return false
            }
            check.heldRoutes = Set(pin.keys.compactMap(layer.observedRoute(for:)))
            guard check.heldRoutes.count == pin.keys.count, !check.heldRoutes.isEmpty else { return false }
        }
        let permitted = await source.permitsAction(check) {
            let unchanged = await files.matches(snapshot)
            guard !Task.isCancelled, mappingForAction(holding: key) == mapping else { return false }
            if !unchanged { invalidateSettings() }
            return unchanged
        }
        return permitted && !Task.isCancelled && mappingForAction(holding: key) == mapping
    }
}

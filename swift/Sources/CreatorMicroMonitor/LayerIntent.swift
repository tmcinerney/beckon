import AppKit
import Foundation
import os

/// Immutable consent tied to the layout and the exact file the user reviewed.
/// Reads occur off the UI actor, including the check at the send boundary.
struct FollowPermission: Sendable {
    let app: FocusIdentity
    let store: PadPreferenceStore
    let snapshot: PadPreferenceStore.Snapshot
    let revision: UInt64

    func isCurrent() -> Bool {
        snapshot.preferences.followApplications && (try? store.load()) == snapshot
    }
}

struct LayerSelection: Sendable {
    let position: LayerPosition
    let from: LayerPosition
    let connection: UInt64
    let intent: LayerIntent
}

/// Cancellation and final admission race on one small critical section. No
/// filesystem or USB work runs under this lock. An admitted write is reconciled
/// by a notification or a status read even if the UI has moved on.
final class LayerIntent: Sendable {
    private enum State: Sendable { case pending, cancelled, admitted }
    private let state = OSAllocatedUnfairLock(initialState: State.pending)
    let permission: FollowPermission?
    let origin: LayerControl.Origin

    init(permission: FollowPermission? = nil, stepping: Bool = false) {
        self.permission = permission
        if permission != nil {
            origin = .application
        } else {
            origin = stepping ? .step : .picker
        }
    }

    func cancel() {
        state.withLock { if $0 == .pending { $0 = .cancelled } }
    }

    func valid(foreground: FocusIdentity?) -> Bool {
        state.withLock { $0 == .pending } && (permission == nil || permission?.app == foreground)
    }

    func admit() -> Bool {
        state.withLock { value in
            guard value == .pending else { return false }
            value = .admitted
            return true
        }
    }

    var current: Bool {
        let app = permission == nil ? nil : FocusIdentity.identify(NSWorkspace.shared.frontmostApplication)
        return valid(foreground: app)
    }
}

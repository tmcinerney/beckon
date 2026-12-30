import Combine
import Foundation

/// A grant covers one local setup. Reconnecting can rebuild operations from
/// discovery, never from a file or from the previous connection's closures.
@MainActor
package final class ActionRecovery: ObservableObject {
    @Published package private(set) var remembered: Bool
    @Published package private(set) var notice: String?
    @Published package private(set) var checking = false
    private let store: LocalApprovalStore?
    var hasStore: Bool { store != nil }
    var current: LocalApproval? { store?.current }
    private var pending = false
    @Published package private(set) var reviewing = false
    private(set) var job: Task<Void, Never>?
    private var run = UUID()

    init(store: LocalApprovalStore?) {
        self.store = store
        remembered = store?.current != nil
    }

    deinit { job?.cancel() }

    func cancel() {
        run = UUID()
        pending = false
        job?.cancel()
        job = nil
        if checking { checking = false }
        if notice != nil { notice = nil }
    }

    func setApproval(_ approval: LocalApproval?) {
        cancel()
        store?.current = approval
        remembered = store?.current != nil
        if store?.current != approval { notice = "Couldn’t update automatic resume on this Mac." }
    }

    func reportSavedKeyWhilePaused() {
        guard !checking, !reviewing else { return }
        notice = "Key saved. Bindings are paused until you check the setup."
    }

    func receipt(on monitor: PadMonitor, for mapping: MappingReview) async -> LocalApproval? {
        guard let pad = await verifiedPad(on: monitor, mapping: mapping),
              let layout = monitor.session.layout else { return nil }
        return LocalApproval(pad: pad, profile: mapping.position.profile, layout: layout,
                             preferences: monitor.preferences, integrations: monitor.integrationSettings)
    }

    func verifiedPad(on monitor: PadMonitor, mapping: MappingReview) async -> PadFingerprint? {
        guard store != nil, !monitor.needsReview, monitor.session.layout != nil,
              let connection = monitor.session.connectionToken,
              let pad = await monitor.listener.source?.fingerprint(connection: connection),
              !Task.isCancelled, monitor.session.connectionToken == connection, mapping == monitor.mappingReview
        else { return nil }
        return pad
    }

    // A reconnect while the user is reviewing the setup must not bypass
    // its explicit Enable button. Dismissing it leaves bindings paused.
    func setReviewing(_ active: Bool) {
        guard active != reviewing else { return }
        reviewing = active
        if active { cancel() }
    }

    /// One opportunity on connection or an explicit return to Live. Normal
    /// presses, late replies and provider errors never create new permission.
    func request() {
        cancel()
        let enabled = store?.current != nil
        if remembered != enabled { remembered = enabled }
        pending = enabled && !reviewing
    }

    fileprivate var canRetry: Bool { remembered && !pending && !checking && !reviewing && store?.current != nil }

    func checkIfReady(on monitor: PadMonitor) {
        guard pending, !monitor.settingsBusy, monitor.acceptsLiveActions, !monitor.session.keyHeld,
              monitor.session.control == .ready, monitor.session.active != nil else { return }
        pending = false
        guard let saved = store?.current, let mapping = monitor.mappingReview,
              monitor.canReviewBindings, !monitor.needsReview else {
            notice = "Automatic resume paused. Review this pad and its settings."
            return
        }
        let token = run
        checking = true
        job = Task { [weak self, weak monitor] in
            guard let self, let monitor, self.run == token else { return }
            defer {
                if self.run == token {
                    self.job = nil
                    self.checking = false
                }
            }
            let result = await self.restore(on: monitor, mapping: mapping, saved: saved)
            guard self.run == token, !Task.isCancelled else { return }
            self.notice = result
        }
    }

    private func restore(on monitor: PadMonitor, mapping: MappingReview, saved: LocalApproval) async -> String? {
        let paused = "Automatic resume paused. Check the pad and review bindings."
        let epoch = monitor.bindings.epoch
        guard await receipt(on: monitor, for: mapping) == saved, store?.current == saved,
              !Task.isCancelled, monitor.mappingReview == mapping, monitor.bindings.epoch == epoch,
              let review = try? await monitor.resolveBindings(receipt: saved),
              review.epoch == epoch, review.mapping == mapping,
              await monitor.permitsLiveAction(mapping), !Task.isCancelled,
              monitor.canReviewBindings, monitor.mappingReview == mapping, monitor.bindings.epoch == epoch,
              store?.current == saved else { return paused }
        if monitor.preferences.hasActiveLayerSettings, !monitor.confirmMapping(mapping) { return paused }
        if monitor.canEnable(review) { monitor.bindings.enable(review) }
        guard review.count < review.rows.count else { return nil }
        let names = Set(review.rows.filter { $0.option == nil }.map(\.providerName)).sorted()
        return names.joined(separator: ", ") + " unavailable. Open the app and retry approved bindings."
    }
}

extension PadMonitor {
    package var canRetryApprovedBindings: Bool {
        recovery.canRetry && acceptsLiveActions && !needsReview && settingsError == nil &&
        mappingReview != nil && bindings.heldKey == nil && bindings.job == nil &&
        bindings.active.count < profileBindings.count
    }

    /// An app that was closed at login may now be ready. Reuse the reconnect
    /// checks only on explicit retry, without running the binding or opening apps.
    package func retryApprovedBindings() {
        guard canRetryApprovedBindings else { return }
        bindings.pause()
        withdrawMapping()
        recovery.request()
        recovery.checkIfReady(on: self)
    }


    /// An explicit pause lasts across restarts. A transport interruption does
    /// not revoke the user's decision to resume on a verified connection.
    package func pauseBindings() {
        keyEdit = nil
        recovery.setApproval(nil)
        bindings.pause()
    }

    package func forgetAutomaticResume() {
        pauseBindings()
        withdrawMapping()
    }
}

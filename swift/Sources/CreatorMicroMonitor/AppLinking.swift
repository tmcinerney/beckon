import AppKit
import Combine
import Foundation

struct LinkedApplication: Equatable, Sendable {
    let name: String
    let bundleID: String
    let path: String?
}

struct FocusIdentity: Equatable, Sendable {
    let bundleID: String
    let path: String?
    let pid: pid_t

    static func identify(_ app: NSRunningApplication?) -> Self? {
        guard let app, let bundle = app.bundleIdentifier, !bundle.isEmpty else { return nil }
        return Self(bundleID: bundle, path: app.bundleURL?.path, pid: app.processIdentifier)
    }
}

/// Reports future activations only. A copied identity can cross into the UI
/// actor. Neither a workspace notification nor a running-app object does.
@MainActor
final class AppFocusObserver {
    private let center: NotificationCenter
    private let identify: @Sendable (Notification) -> FocusIdentity?
    private let frontmost: () -> FocusIdentity?
    private let onFocus: (FocusIdentity) -> Void
    private var observation: AnyCancellable?
    private var generation = 0

    convenience init(onFocus: @escaping (FocusIdentity) -> Void) {
        self.init(center: NSWorkspace.shared.notificationCenter, identify: {
            FocusIdentity.identify($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }, frontmost: {
            FocusIdentity.identify(NSWorkspace.shared.frontmostApplication)
        }, onFocus: onFocus)
    }

    init(center: NotificationCenter, identify: @escaping @Sendable (Notification) -> FocusIdentity?,
         frontmost: @escaping () -> FocusIdentity?, onFocus: @escaping (FocusIdentity) -> Void) {
        self.center = center
        self.identify = identify
        self.frontmost = frontmost
        self.onFocus = onFocus
    }

    func start() {
        guard observation == nil else { return }
        generation += 1
        let subscription = generation
        let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                       object: nil, queue: .main) { [weak self, identify] notification in
            guard let app = identify(notification) else { return }
            MainActor.assumeIsolated {
                guard let self, self.generation == subscription, self.frontmost() == app else { return }
                self.onFocus(app)
            }
        }
        observation = AnyCancellable { [center] in center.removeObserver(token) }
    }

    func stop() {
        generation += 1
        observation = nil
    }
}

/// Owns both directions. A submitted Workspace request can outlive the task
/// waiting for it, so retiring a connection differs from cancelling a job.
@MainActor
final class AppLinking {
    private let ownBundleID: String?
    private let workspace: LayerAppWorkspace
    private var observer: AppFocusObserver?
    private var selection: LayerIntent?
    private(set) var activation: Task<Void, Never>?
    private var activationForeground: FocusIdentity?
    private var echoes = [Echo]()

    private struct Echo {
        let id = UUID()
        let app: FocusIdentity
        let origin: MappingReview
        let expires: ContinuousClock.Instant
    }

    init(ownBundleID: String?, workspace: LayerAppWorkspace) {
        self.ownBundleID = ownBundleID
        self.workspace = workspace
    }

    deinit {
        activation?.cancel()
        selection?.cancel()
    }

    func beginSelection(_ request: LayerIntent) {
        if selection !== request { cancelSelection() }
        selection = request
    }

    func cancelSelection() {
        selection?.cancel()
        selection = nil
    }

    func cancelActivation() {
        activation?.cancel()
        activation = nil
        activationForeground = nil
    }

    func observeWorkspace(on monitor: PadMonitor) {
        observer = AppFocusObserver { [weak monitor] in _ = monitor?.focused($0) }
    }

    // A temporary pause such as Browse still consumes submitted activations.
    // Losing device confirmation ends observation and retires old requests.
    func setObservation(_ enabled: Bool) {
        if enabled {
            observer?.start()
        } else {
            observer?.stop()
            echoes.removeAll()
        }
    }

    func focused(_ app: FocusIdentity, on monitor: PadMonitor) -> Task<Void, Never>? {
        // Consume once, including while temporarily paused. A late echo must
        // neither replace a newer intent nor clear another layer's warning.
        let now = workspace.now()
        echoes.removeAll { $0.expires <= now }
        if let index = echoes.firstIndex(where: { $0.app == app }) {
            let receipt = echoes.remove(at: index)
            if receipt.origin == monitor.mappingReview, monitor.appFocusResult != nil {
                monitor.appFocusResult = nil
            }
            return nil
        }
        // The user can switch away and back during the sensor delay. A final
        // frontmost check alone would miss that intervening change.
        if let activationForeground, app != activationForeground { cancelActivation() }
        if selection?.permission != nil { cancelSelection() }
        guard app.bundleID != ownBundleID, monitor.appLinksReady, let active = monitor.session.active,
              let layout = monitor.session.layout,
              let target = LayerAppLinks(layout, profile: active.profile, preferences: monitor.preferences)
                    .layer(for: app) else { return nil }
        // A deliberate activation clears a previous closed or declined notice
        // even when only layer-to-app focus is enabled.
        if target == active {
            if monitor.appFocusResult != nil { monitor.appFocusResult = nil }
            return nil
        }
        guard monitor.following, monitor.session.canSelectLayer, let snapshot = monitor.snapshot,
              let revision = monitor.settingsRevision else { return nil }
        let permission = FollowPermission(app: app, store: monitor.files.store, snapshot: snapshot, revision: revision)
        let request = LayerIntent(permission: permission)
        beginSelection(request)
        cancelActivation()
        // The activation may be a result of a bound tap. Selecting a layer
        // interrupts actions, so let the tap finish verifying its result first.
        let verifying = monitor.bindings.job
        return Task { [weak self, weak monitor, files = monitor.files] in
            await verifying?.value
            let current = await files.matches(snapshot)
            guard !Task.isCancelled, let self, self.selection === request, let monitor, monitor.following,
                  monitor.bindings.job == nil,
                  monitor.session.active == active, monitor.settingsRevision == revision else { return }
            guard current else { monitor.invalidateSettings(); return }
            monitor.select(target, with: request)
        }
    }

    func layerChanged(_ change: ConfirmedLayerChange, on monitor: PadMonitor) {
        guard change.source != .application, monitor.preferences.focusLinkedApplications,
              let layout = monitor.session.layout,
              let link = LayerAppLinks(layout, profile: change.review.position.profile,
                                       preferences: monitor.preferences).app(at: change.review.position),
              link.bundleID != ownBundleID, let foreground = workspace.frontmost(),
              change.source == .sensor || foreground.bundleID == ownBundleID else { return }
        let delay = monitor.preferences.layerFocusDelay.duration
        activationForeground = foreground
        activation = Task { [weak self, weak monitor, workspace] in
            if change.source == .sensor || change.source == .step {
                do { try await workspace.settle(delay) } catch { return }
            }
            guard let monitor, await monitor.permitsLiveAction(change.review),
                  monitor.appLinksReady, monitor.preferences.focusLinkedApplications else { return }
            let result = await workspace.focus(link, from: foreground) { [weak self] app in
                guard let self, !Task.isCancelled else { return false }
                return await self.submit(app, from: change.review)
            }
            guard !Task.isCancelled, monitor.mappingReview == change.review else { return }
            monitor.appFocusResult = result
        }
    }

    private func submit(_ app: FocusIdentity, from origin: MappingReview) async -> Bool {
        let now = workspace.now()
        echoes.removeAll { $0.expires <= now }
        // A rapid return to the same app shares its pending request. The
        // caller still verifies foreground, and only one echo is expected.
        if echoes.contains(where: { $0.app == app }) { return true }
        if echoes.count >= 16 { echoes.removeFirst() }
        // Register before suspending. The notification may precede completion.
        let echo = Echo(app: app, origin: origin, expires: now + .seconds(2))
        echoes.append(echo)
        let accepted = await workspace.activate(app)
        // Cancellation can mask a successfully submitted macOS request.
        if !accepted && !Task.isCancelled { echoes.removeAll { $0.id == echo.id } }
        return accepted
    }
}

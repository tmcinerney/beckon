import Foundation
import os

/// One owner for the native callback queue, the file checks and the timers.
/// All handle creation, reads and writes take place on the device queue.
/// Only immutable selection requests and status messages cross it.
final class PadSource: PadFeed, Sendable {
    struct Configuration: Sendable {
        var driver: @Sendable (DispatchQueue) -> DeviceTransport = { HIDConnection(queue: $0) }
        var cacheRoot = InputCache.root
        var leaseURL = ControllerLease.url
        var ownerPresent: @Sendable () -> Bool = { ControllerPresence.detected }
        var intentCurrent: @Sendable (LayerIntent) -> Bool = { $0.current }
    }

    private let queue = DispatchQueue(label: "sh.trav.beckon.preview.pad", qos: .userInitiated)
    private let lifetime = DeviceLifetime()
    // A session owns non-Sendable IOKit handles. Construct and use it only
    // on the callback queue. The reference never escapes this storage.
    private let storage = OSAllocatedUnfairLock<DeviceSession?>(uncheckedState: nil)

    init(configuration: Configuration = Configuration(), emit: @escaping @Sendable (Message) -> Void) {
        queue.async { [weak self] in
            guard let self, self.lifetime.active else { return }
            self.storage.withLock { slot in
                let session = DeviceSession(
                    driver: configuration.driver(self.queue),
                    lifetime: self.lifetime,
                    cacheRoot: configuration.cacheRoot,
                    leaseURL: configuration.leaseURL,
                    ownerPresent: configuration.ownerPresent,
                    intentCurrent: configuration.intentCurrent,
                    emit: emit, schedule: { [weak self] in self?.schedule($0) })
                slot = session
                session.start()
            }
            self.watch()
        }
    }

    private func watch() {
        guard lifetime.active else { return }
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.lifetime.active else { return }
            self.storage.withLock { _ = $0?.checkEnvironment() }
            self.watch()
        }
    }

    @MainActor
    func permitsAction(_ request: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        let check: LayoutCheck? = await withCheckedContinuation { continuation in
            queue.async { [storage] in
                continuation.resume(returning: storage.withLock { $0?.prepareAction(request) })
            }
        }
        guard let check, !Task.isCancelled else { return false }
        let revision = await Task.detached(priority: .userInitiated) { check.readRevision() }.value
        // Settings can take time to load. Check ownership and the current
        // device again after both file reads, immediately before the effect.
        guard !Task.isCancelled, await consent(), !Task.isCancelled else { return false }
        return await withCheckedContinuation { continuation in
            queue.async { [storage] in
                let allowed = storage.withLock { $0?.permitsAction(request, check: check, revision: revision) }
                continuation.resume(returning: allowed == true)
            }
        }
    }

    @MainActor
    func fingerprint(connection: UInt64) async -> PadFingerprint? {
        guard !Task.isCancelled else { return nil }
        let identity: PadFingerprint? = await withCheckedContinuation { continuation in
            queue.async { [storage] in
                continuation.resume(returning: storage.withLock { $0?.fingerprint(connection: connection) })
            }
        }
        return Task.isCancelled ? nil : identity
    }

    func select(_ request: LayerSelection) {
        queue.async { [storage] in storage.withLock { $0?.select(request) } }
    }

    func preview(_ request: GlowSelection) {
        queue.async { [storage] in storage.withLock { $0?.preview(request) } }
    }

    func setKeyLighting(_ request: KeyLightingSelection) {
        queue.async { [storage] in storage.withLock { $0?.setKeyLighting(request) } }
    }

    func clearKeyLighting(connection: UInt64) {
        queue.async { [storage] in storage.withLock { $0?.clearKeyLighting(connection: connection) } }
    }

    private func schedule(_ job: DeviceJob) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch job {
        case .validate(let check):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self, self.lifetime.active else { return }
                let revision = check.readRevision()
                self.queue.async { [storage = self.storage] in
                    storage.withLock { $0?.finish(check, revision: revision) }
                }
            }
        case .keyLightingReady(let connection, let id):
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                self?.storage.withLock { $0?.resumeKeyLighting(connection: connection, requestID: id) }
            }
        case .agentLightingReady(let connection, let wait):
            // Leave a gap after the reply like Input. Bound the wait for a
            // silent pad so one missing reply cannot stall a whole layer.
            let delay: DispatchTimeInterval = switch wait {
            case .reply: .milliseconds(250)
            case .spacing: .milliseconds(50)
            }
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.storage.withLock { $0?.resumeAgentLighting(connection: connection, wait: wait) }
            }
        case .keyLightingDeadline(let connection, let id):
            queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
                self?.storage.withLock { $0?.expireKeyLighting(connection: connection, requestID: id) }
            }
        case .deadline(let connection, let request):
            let delay: DispatchTimeInterval = request.layer == nil ? .seconds(3) : .milliseconds(700)
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.storage.withLock { $0?.expire(request, connection: connection) }
            }
        }
    }

    @MainActor
    func stop(whenDrained done: @escaping @MainActor @Sendable () -> Void) {
        lifetime.retire()
        queue.async { [storage] in
            storage.withLock { slot in
                guard let session = slot else { return DispatchQueue.main.async { done() } }
                slot = nil
                session.close { DispatchQueue.main.async { done() } }
            }
        }
    }

    deinit {
        lifetime.retire()
        queue.async { [storage] in
            storage.withLock { slot in
                slot?.close {}
                slot = nil
            }
        }
    }
}

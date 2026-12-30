import Foundation
import os

struct PadDevice: Sendable, Equatable {
    let id: UInt
    let transport: Transport
    let serial: String?
    let product: Int?
}

enum DeviceInput {
    case attached(PadDevice)
    case removed(UInt)
    case report(UInt, UInt32, [UInt8], Int)
    case failed(PadLink)
}

/// Callbacks are delivered on the transport's one serial queue.
protocol DeviceTransport: AnyObject {
    func open(receive: @escaping (DeviceInput) -> Void) -> PadLink?
    func write(_ report: [UInt8], to device: UInt) -> Bool
    func close(_ done: @escaping () -> Void)
}

/// Live actions and layer writes re-read Input off the callback queue,
/// then check that no input or connection change raced the read.
struct LayoutCheck: Sendable {
    let generation: UInt64
    let action: LiveActionCheck?
    let root: URL
    let device: PadDevice

    func readRevision() -> String? {
        try? CachedDeviceLayout(root: root, device: device).layout.revision
    }
}

struct SelectionCheck: Sendable {
    let selection: LayerSelection
    let layout: LayoutCheck

    func readRevision() -> String? { layout.readRevision() }
}

enum DeviceJob: Sendable {
    case validate(SelectionCheck)
    case deadline(UInt64, LayerRequest)
    case keyLightingReady(connection: UInt64, requestID: Int)
    case agentLightingReady(connection: UInt64, wait: AgentLightWait)
    case keyLightingDeadline(connection: UInt64, requestID: Int)
}

/// Stop invalidates queued work immediately, including outstanding readbacks.
/// A native operation admitted before Stop drains asynchronously.
final class DeviceLifetime: Sendable {
    private let live = OSAllocatedUnfairLock(initialState: true)
    var active: Bool { live.withLock { $0 } }

    func retire() { live.withLock { $0 = false } }

    func admit(_ intent: LayerIntent? = nil) -> Bool {
        live.withLock { active in active && (intent?.admit() ?? true) }
    }
}

final class DeviceSession {
    private let driver: DeviceTransport
    private let lifetime: DeviceLifetime
    private let cacheRoot: URL
    private let leaseURL: URL
    private let ownerPresent: () -> Bool
    private let intentCurrent: (LayerIntent) -> Bool
    private let emit: (Message) -> Void
    private let schedule: (DeviceJob) -> Void
    private var lease: ControllerLease?
    private var devices: [UInt: PadDevice] = [:]
    // Keep partially received reports and raw down evidence per physical
    // device while two pads are attached. Neither pad may be controlled then.
    private var streams = [UInt: WireDecoder]()
    private var suspended = [UInt: LayerSwitch]()
    private var layers = LayerSwitch()
    private var previewReply: LayerRequest?
    private lazy var keyLighting = KeyLightingSession(
        access: { [weak self] retiring in self?.keyLightingAccess(retiring: retiring) },
        admit: { [weak self] intent in
            guard let self, self.checkEnvironment() else { return false }
            return self.lifetime.admit(intent)
        },
        write: { [weak self] reports, device in
            guard let self else { return false }
            return reports.allSatisfy { self.driver.write($0, to: device.id) }
        },
        fail: { [weak self] in self?.fail(.unavailable) }, emit: emit, schedule: schedule)
    private var cache: CachedDeviceLayout?
    private var connection: UInt64 = 0
    private var inputs = ActionContinuity()

    private var device: PadDevice? { devices.count == 1 ? devices.values.first : nil }

    init(driver: DeviceTransport, lifetime: DeviceLifetime, cacheRoot: URL, leaseURL: URL,
         ownerPresent: @escaping () -> Bool, intentCurrent: @escaping (LayerIntent) -> Bool,
         emit: @escaping (Message) -> Void, schedule: @escaping (DeviceJob) -> Void) {
        self.driver = driver
        self.lifetime = lifetime
        self.cacheRoot = cacheRoot
        self.leaseURL = leaseURL
        self.ownerPresent = ownerPresent
        self.intentCurrent = intentCurrent
        self.emit = emit
        self.schedule = schedule
    }

    func start() {
        guard lifetime.active, lease == nil else { return }
        guard !ownerPresent(), let acquired = ControllerLease(url: leaseURL) else {
            return fail(.otherController)
        }
        guard !ownerPresent() else { return fail(.otherController) }
        guard lifetime.admit() else { return }
        lease = acquired
        if let failure = driver.open(receive: { [weak self] input in self?.receive(input) }) {
            fail(failure)
        }
    }

    private func fail(_ link: PadLink) {
        guard lifetime.active else { return }
        lifetime.retire()
        keyLighting.reset()
        emit(.link(link))
    }

    func close(_ done: @escaping () -> Void) {
        lifetime.retire()
        guard lease != nil else { return done() }
        keyLighting.restore(retiring: true)
        driver.close { [self] in
            lease = nil
            done()
        }
    }

    private func receive(_ input: DeviceInput) {
        guard lifetime.active else { return }
        switch input {
        case .attached(let device):
            guard devices[device.id] == nil else { return }
            if let previous = self.device {
                suspended[previous.id] = LayerSwitch(holding: layers.down)
            }
            devices[device.id] = device
            streams[device.id] = WireDecoder()
            changed()
        case .removed(let id):
            guard devices.removeValue(forKey: id) != nil else { return }
            streams[id] = nil
            suspended[id] = nil
            changed()
        case .report(let sender, let id, let bytes, let time):
            guard devices[sender] != nil else { return }
            guard sender == device?.id else {
                let events = streams[sender]?.receive(bytes, reportID: id) ?? []
                for event in events {
                    if case .edge = event { _ = suspended[sender, default: LayerSwitch()].consume(event) }
                }
                return
            }
            let valid = checkEnvironment()
            guard lifetime.active else { return }
            let events = streams[sender]?.receive(bytes, reportID: id, pending: layers.pending ?? previewReply,
                                                  keyLighting: keyLighting.pendingRequests) ?? []
            guard streams[sender]?.damaged != true else { return streamLost() }
            for event in events {
                guard valid else {
                    // A stale layout cannot identify keys, but a raw release
                    // can still end a settings lockout without a reload.
                    if case .edge = event {
                        _ = layers.consume(event)
                        publish(nil, at: time)
                    }
                    continue
                }
                // A physical selector cannot prove that the saved map belongs
                // to this pad. Keep raw contacts for diagnostics and edit guards.
                if layers.control == .browseOnly {
                    guard case .edge = event else { continue }
                }
                if keyLighting.acceptReply(event, connection: connection, position: layers.active) || acceptPreviewReply(event) { continue }
                let previousLayer = layers.active
                let before = layers.control
                let observation = layers.consume(event)
                inputs.input(event, contacts: layers.down)
                if layers.active != previousLayer { previewReply = nil }
                if layers.active != previousLayer || observation == .invalidLayer {
                    keyLighting.restore(position: previousLayer)
                    guard lifetime.active else { return }
                }
                if case .reply(.status(_, _, let power)) = event, case .layer = observation {
                    emit(.power(connection, power))
                }
                if observation == .invalidLayer {
                    layers.refreshStatus()
                    if let request = layers.pending { send(request) }
                }
                if observation != nil || before != layers.control {
                    let source = confirmedSource(of: observation, event: event, before: before)
                    publish(observation, at: time, source: source)
                }
            }
        case .failed(let link):
            fail(link)
        }
    }

    /// Only the device can tell a raw selector from a status reply. A
    /// correlated readback can complete a picker or follow, never a sensor.
    private func confirmedSource(of observation: PadEvent?, event: PadEvent,
                                 before: LayerControl) -> ConfirmedLayerChange.Source? {
        guard case .layer(let position) = observation, layers.control == .ready else { return nil }
        switch before {
        case .changing(let target, let origin) where target == position:
            switch origin {
            case .picker: return .picker
            case .step: return .step
            case .application: return .application
            }
        // A rejection is final. Following a conflicting readback (.different),
        // the next selector could be a late response to the admitted switch.
        // Use it to restore .ready without triggering actions.
        case .ready, .rejected:
            if case .layer = event { return .sensor }
            return nil
        default: return nil
        }
    }

    private func changed() {
        connection += 1
        inputs = ActionContinuity()
        keyLighting.reset()
        previewReply = nil
        cache = nil
        guard let device else { return emit(.link(devices.isEmpty ? .waiting : .multiple)) }
        layers = LayerSwitch(holding: suspended.removeValue(forKey: device.id)?.down ?? [])
        guard checkEnvironment() else { return }
        do {
            let snapshot = try CachedDeviceLayout(root: cacheRoot, device: device)
            guard lifetime.active else { return }
            cache = snapshot
            emit(.connected(connection, device.transport, .success(snapshot.layout)))
            if device.serial?.isEmpty == false, device.product != nil {
                layers.start(snapshot.layout)
            }
        } catch {
            emit(.connected(connection, device.transport, .failure(error as? InputLayout.Problem ?? .invalid)))
        }
        // A held switch can survive the removal of a second pad, even in Browse.
        if layers.control != .browseOnly || !layers.down.isEmpty { publish() }
        if let request = layers.pending { send(request) }
    }

    private func streamLost() {
        // A final clear still verifies exclusive ownership and the same cache.
        // Stop before any later report can be mistaken for a new action.
        keyLighting.restore(retiring: true)
        fail(.unavailable)
    }

    @discardableResult
    func checkEnvironment(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard lifetime.active else { return false }
        guard !ownerPresent() else { fail(.otherController); return false }
        if let cache, !cache.current {
            invalidateLayout()
            return false
        }
        if let device, streams[device.id]?.expired(at: uptime) == true {
            streamLost()
            return false
        }
        return layers.control != .layoutChanged
    }

    private func invalidateLayout() {
        // A changed mapping is no longer authority to address the old IDs.
        keyLighting.reset()
        previewReply = nil
        cache = nil
        layers.invalidateLayout()
        publish(.invalidLayer)
    }

    private func publish(_ event: PadEvent? = nil, at time: Int? = nil,
                         source: ConfirmedLayerChange.Source? = nil) {
        guard lifetime.active else { return }
        let ms = time ?? Int(ProcessInfo.processInfo.systemUptime * 1_000)
        emit(.activity(connection, event, ms, layers.control, !layers.down.isEmpty, source: source))
    }

    private func layoutCheck(for device: PadDevice, action: LiveActionCheck? = nil) -> LayoutCheck {
        LayoutCheck(generation: inputs.sequence, action: action, root: cacheRoot, device: device)
    }

    private func validated(_ check: LayoutCheck, revision: String?) -> Bool {
        guard inputs.permits(check), check.device == device, checkEnvironment() else { return false }
        guard let revision, revision == cache?.layout.revision else {
            invalidateLayout()
            return false
        }
        return true
    }

    func fingerprint(connection token: UInt64) -> PadFingerprint? {
        guard connection == token, lease != nil, let device, layers.control == .ready,
              layers.pending == nil, let active = layers.active, checkEnvironment(),
              cache?.layout[active] != nil, lifetime.admit() else { return nil }
        return PadFingerprint(product: device.product, serial: device.serial)
    }

    private func eligible(_ request: LiveActionCheck) -> Bool {
        lifetime.active && connection == request.connection && layers.control == .ready &&
        layers.active == request.position && layers.pending == nil && request.permits(contacts: layers.down) &&
        cache?.layout.revision == request.revision
    }

    func prepareAction(_ request: LiveActionCheck) -> LayoutCheck? {
        guard eligible(request), let device, checkEnvironment() else { return nil }
        inputs.begin(request, contacts: layers.down)
        return layoutCheck(for: device, action: request)
    }

    func permitsAction(_ request: LiveActionCheck, check: LayoutCheck, revision: String?) -> Bool {
        check.action == request && eligible(request) && validated(check, revision: revision) && lifetime.active
    }

    private func eligible(_ selection: LayerSelection) -> Bool {
        guard lifetime.active, selection.connection == connection, device != nil,
              layers.pending == nil, layers.active == selection.from, layers.down.isEmpty,
              layers.control.selectable else { return false }
        return (selection.intent.permission == nil || layers.control == .ready) && intentCurrent(selection.intent)
    }

    func select(_ selection: LayerSelection) {
        guard eligible(selection), let device, checkEnvironment() else { return }
        schedule(.validate(SelectionCheck(selection: selection, layout: layoutCheck(for: device))))
    }

    func finish(_ check: SelectionCheck, revision: String?) {
        let selection = check.selection
        guard eligible(selection), validated(check.layout, revision: revision) else { return }
        let intent = selection.intent
        if let permission = intent.permission {
            guard permission.isCurrent() else {
                emit(.preferencesChanged(permission.revision))
                return
            }
        }
        // Prepare on a copy. A cancelled request must not leave the session
        // waiting for an acknowledgement of a report it never sent.
        var planned = layers
        planned.select(selection.position, from: selection.from,
                       origin: intent.origin)
        guard let request = planned.pending, let device, checkEnvironment(), intentCurrent(intent),
              lifetime.admit(intent) else { return }
        layers = planned
        previewReply = nil
        publish()
        write(request, to: device)
    }

    /// Admit one whole preview on the same serial queue as layer control.
    /// A short write can leave the pad inside a partial JSON frame. Retire
    /// this connection rather than appending a second request or retrying.
    func preview(_ change: GlowSelection) {
        guard lifetime.active, connection == change.connection,
              let device, device.transport == change.transport,
              layers.active == change.position, layers.control == .ready,
              layers.pending == nil, layers.down.isEmpty, checkEnvironment(),
              let layout = cache?.layout, let layer = layout[change.position],
              change.snapshot.preferences.layoutRevision == layout.revision else { return }
        let mode = change.snapshot.preferences.glow(for: device.transport)
        guard mode != .device, change.intent.current else { return }
        guard let id = LayerRequestIDs.process.next() else { return }
        let request = LayerRequest(lightingID: id)
        guard let frames = LayerGlow(layer.lighting, mode: mode, request: request)?.reports() else {
            emit(.glow(connection, change.position, .unavailable))
            return
        }
        guard (try? change.store.load()) == change.snapshot else {
            emit(.preferencesChanged(change.revision))
            return
        }
        guard checkEnvironment(), lifetime.admit(change.intent) else { return }
        previewReply = request
        for frame in frames {
            guard driver.write(frame, to: device.id) else {
                previewReply = nil
                fail(.unavailable)
                return
            }
        }
        schedule(.deadline(connection, request))
        emit(.glow(connection, change.position, .sent))
    }

    private func acceptPreviewReply(_ event: PadEvent) -> Bool {
        guard let pending = previewReply, let position = layers.active,
              case .reply(let reply) = event else { return false }
        let status: GlowStatus
        switch reply {
        case .acknowledged(let id) where id == pending.id: status = .accepted
        case .rejected(let id) where id == pending.id: status = .rejected
        default: return false
        }
        previewReply = nil
        emit(.glow(connection, position, status))
        return true
    }

    func expire(_ request: LayerRequest, connection token: UInt64) {
        guard connection == token, request == layers.pending || request == previewReply,
              checkEnvironment() else { return }
        if request == previewReply {
            previewReply = nil
            if let position = layers.active { emit(.glow(connection, position, .unconfirmed)) }
            return
        }
        let observation = layers.expired(request)
        if observation == .invalidLayer { keyLighting.restore() }
        publish(observation)
        if let readback = layers.pending { send(readback) }
    }

    private func send(_ request: LayerRequest) {
        guard let device, layers.pending == request, checkEnvironment(), lifetime.admit() else { return }
        write(request, to: device)
    }

    private func write(_ request: LayerRequest, to device: PadDevice) {
        guard let bytes = request.report(), driver.write(bytes, to: device.id) else {
            let event = layers.failed()
            publish(event)
            return
        }
        schedule(.deadline(connection, request))
    }
}

extension DeviceSession {
    func setKeyLighting(_ request: KeyLightingSelection) { keyLighting.set(request) }

    func clearKeyLighting(connection token: UInt64) {
        guard connection == token, lifetime.active else { return }
        keyLighting.restore()
    }

    func resumeKeyLighting(connection token: UInt64, requestID: Int) {
        guard connection == token, lifetime.active else { return }
        keyLighting.resume(requestID: requestID)
    }

    func resumeAgentLighting(connection token: UInt64, wait: AgentLightWait) {
        guard connection == token, lifetime.active else { return }
        keyLighting.resumeAgent(after: wait)
    }

    func expireKeyLighting(connection token: UInt64, requestID: Int) {
        guard connection == token, lifetime.active else { return }
        keyLighting.expire(connection: token, requestID: requestID, position: layers.active)
    }

    private func keyLightingAccess(retiring: Bool) -> KeyLightingSession.Access? {
        guard lease != nil, let device, device.serial?.isEmpty == false, device.product != nil else { return nil }
        // The final release can drain after Stop while the same lease and
        // cached device identity still belong to this callback queue.
        if retiring {
            guard !ownerPresent(), cache?.current == true else { return nil }
        } else {
            guard checkEnvironment() else { return nil }
        }
        guard let layout = cache?.layout else { return nil }
        return .init(device: device, connection: connection, layout: layout, position: layers.active,
                     selectionReady: layers.control == .ready && layers.pending == nil, down: layers.down)
    }
}

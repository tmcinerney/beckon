import Foundation

/// Owns queued LED updates and the IDs painted during one listener run.
/// All calls, including transport callbacks, run on the HID queue.
final class KeyLightingSession {
    struct Access {
        let device: PadDevice
        let connection: UInt64
        let layout: InputLayout
        let position: LayerPosition?
        let selectionReady: Bool
        let down: Set<String>

        func matches(_ request: KeyLightingSelection) -> Bool {
            selectionReady && connection == request.connection && position == request.position &&
                layout.revision == request.layoutRevision
        }
    }

    private struct Update {
        let group: KeyLightingGroup
        let request: KeyLightingSelection
        var retrying = false
    }

    private struct Paint {
        let requestID: Int
        let appearance: KeyLightingAppearance
        var retry: Update?
    }

    private let access: (_ retiring: Bool) -> Access?
    private let admit: (LayerIntent?) -> Bool
    private let write: ([[UInt8]], PadDevice) -> Bool
    private let fail: () -> Void
    private let emit: (Message) -> Void
    private let schedule: (DeviceJob) -> Void
    private var queue: [Update] = []
    private var sent: [KeyLightingGroup: Paint] = [:]
    private var replies = KeyLightingReplies()
    private var cooldown: Int?
    private var agentWait: AgentLightWait?
    private var agentBatch: Int?
    private var unavailable = false

    var pendingRequests: [LayerRequest] { replies.requests }

    init(access: @escaping (Bool) -> Access?, admit: @escaping (LayerIntent?) -> Bool,
         write: @escaping ([[UInt8]], PadDevice) -> Bool, fail: @escaping () -> Void,
         emit: @escaping (Message) -> Void, schedule: @escaping (DeviceJob) -> Void) {
        self.access = access
        self.admit = admit
        self.write = write
        self.fail = fail
        self.emit = emit
        self.schedule = schedule
    }

    func reset() {
        queue.removeAll()
        sent.removeAll()
        replies = KeyLightingReplies()
        cooldown = nil
        agentWait = nil
        agentBatch = nil
        unavailable = false
    }

    func set(_ request: KeyLightingSelection) {
        guard let access = access(false), access.matches(request), let layer = access.layout[request.position],
              let group = KeyLightingGroup(keys: request.keys, in: layer),
              request.appearance == .clear || request.snapshot.preferences.members(of: group.keys[0]) == group.keys
        else { return }
        // Replace an unsent update for this cap, including a quick release.
        sent[group]?.retry = nil
        queue.removeAll { $0.group == group }
        let update = Update(group: group, request: request)
        if case .clear = request.appearance { queue.insert(update, at: 0) }
        else { queue.append(update) }
        flush()
    }

    func resume(requestID: Int) {
        guard cooldown == requestID else { return }
        cooldown = nil
        flush()
    }

    func resumeAgent(after wait: AgentLightWait) {
        guard agentWait == wait else { return }
        agentWait = nil
        flush()
    }

    private func paceAgents(_ wait: AgentLightWait, connection: UInt64) {
        agentWait = wait
        schedule(.agentLightingReady(connection: connection, wait: wait))
    }

    func expire(connection: UInt64, requestID: Int, position: LayerPosition?) {
        guard let result = replies.resolve(requestID, accepted: false) else { return }
        report(result, status: .unconfirmed, connection: connection, position: position)
        // Each key has its own request. A reply for the last key says
        // nothing about missing replies for the other keys in the batch.
        if let retry = takeRetry(requestID) {
            queue.append(retry)
            flush()
        }
    }

    private func takeRetry(_ id: Int) -> Update? {
        guard let (group, paint) = sent.first(where: { $0.value.requestID == id }) else { return nil }
        sent[group]?.retry = nil
        return paint.retry
    }

    func acceptReply(_ event: PadEvent, connection: UInt64, position: LayerPosition?) -> Bool {
        guard case .reply(let response) = event else { return false }
        let id: Int
        let status: GlowStatus
        switch response {
        case .acknowledged(let requestID):
            id = requestID
            status = .accepted
        case .rejected(let requestID):
            id = requestID
            status = .rejected
        case .status:
            return false
        }
        guard let result = replies.resolve(id, accepted: status == .accepted) else { return false }
        if agentWait == .reply(id) { paceAgents(.spacing(id), connection: connection) }
        _ = takeRetry(id)
        report(result, status: status, connection: connection, position: position)
        return true
    }

    private func report(_ result: KeyLightingReplies.Resolution, status: GlowStatus, connection: UInt64,
                        position: LayerPosition?) {
        let entry = result.entry
        // An explicit refusal disables feedback for the connection. Keep that
        // warning visible after a switch. Silence belongs to the original layer.
        let connectionWarning = status == .rejected && (
            result.newest || result.cleanupUnconfirmed || sent.values.contains { $0.requestID == entry.request.id }
        )
        if connectionWarning { unavailable = true }
        guard let layer = entry.position else { return }
        if let receipt = entry.agent {
            emit(.agentLight(connection, layer, receipt, status))
        }
        let report = KeyLightReport(restoring: entry.clears, count: entry.ids.count, status: status)
        if result.newest || connectionWarning {
            emit(.keyLighting(connection, connectionWarning ? position ?? layer : layer, report))
        } else if result.latestOfKind {
            emit(.keyLightingHistory(connection, layer, report))
        }
    }

    private func flush() {
        guard cooldown == nil else { return }
        // A physical press or release can pass a waiting status update.
        while let index = queue.firstIndex(where: { agentWait == nil || !$0.request.agentStatus }) {
            if apply(queue.remove(at: index)) { return }
        }
    }

    private func apply(_ update: Update) -> Bool {
        let request = update.request
        let group = update.group
        guard let access = access(false), access.matches(request) else { return false }
        let appearance: KeyLightingAppearance
        let ids: [Int]
        var retry: Update?
        switch request.appearance {
        case .clear:
            ids = replies.needsClear(group.ids)
            guard !ids.isEmpty, admit(nil) else { return false }
            appearance = .clear
        case .effect(var light):
            let preferences = request.snapshot.preferences
            let mode = preferences.keyLighting(for: access.device.transport)
            let routes = Set(group.ids.map { "SA_\($0)" })
            let held = !access.down.isDisjoint(with: routes)
            let binding = preferences.bindings.first {
                $0.id.position == request.position && $0.keys == group.keys && $0.matches(access.layout)
            }
            // Only tap actions can supply steady agent feedback. A hold cue
            // still requires its exclusive physical contact when sent.
            let steady = mode == .agents && binding?.trigger == .tap
            let bluetoothStatus = steady && !held && access.device.transport == .bluetooth
            guard !update.retrying || bluetoothStatus,
                  let intent = update.retrying ? request.statusRetry : request.intent else { return false }
            guard mode != .off, preferences.layoutRevision == access.layout.revision, !unavailable,
                  held || steady, binding?.trigger != .hold || access.down.isSubset(of: routes),
                  intent.current, light.valid, light.effect != .off
            else { return false }
            let limit = preferences.glow(for: access.device.transport) == .dim ? 0.25 : 1
            light.brightness = min(light.brightness, limit)
            appearance = .effect(light)
            ids = group.ids
            if update.retrying {
                guard sent[group]?.appearance == appearance else { return false }
            } else {
                guard sent[group]?.appearance != appearance else { return false }
                if bluetoothStatus, request.statusRetry != nil {
                    retry = Update(group: group, request: request, retrying: true)
                }
            }
            guard replies.canPaint(ids) else {
                emit(.keyLighting(access.connection, request.position,
                                  .init(restoring: false, count: ids.count, status: .unavailable)))
                return false
            }
            guard (try? request.store.load()) == request.snapshot else {
                emit(.preferencesChanged(request.settingsRevision))
                return false
            }
            guard admit(intent) else { return false }
        }
        let entryKey = request.purpose == .agentEntry ? group.keys.first : nil
        guard let id = send(ids: ids, appearance: appearance, access: access, position: request.position, entryKey: entryKey)
        else { return false }
        if request.agentStatus, access.device.transport == .bluetooth, appearance != .clear {
            paceAgents(.reply(id), connection: access.connection)
        }
        sent[group] = appearance == .clear ? nil : Paint(requestID: id, appearance: appearance, retry: retry)
        return true
    }

    func restore(position: LayerPosition? = nil, retiring: Bool = false) {
        queue.removeAll()
        agentWait = nil
        agentBatch = nil
        for group in sent.keys { sent[group]?.retry = nil }
        let owned = replies.ownedIDs
        let ids = retiring ? owned : replies.needsClear(owned)
        guard !ids.isEmpty, let access = access(retiring), retiring || admit(nil) else { return }
        if send(ids: ids, appearance: .clear, access: access,
                position: position ?? access.position, retiring: retiring) != nil {
            sent.removeAll()
        }
    }

    private func send(ids: [Int], appearance: KeyLightingAppearance, access: Access,
                      position: LayerPosition?, entryKey: Int? = nil, retiring: Bool = false) -> Int? {
        func publish(_ status: GlowStatus) {
            guard let position else { return }
            let report = KeyLightReport(restoring: appearance == .clear, count: ids.count, status: status)
            emit(.keyLighting(access.connection, position, report))
        }
        guard let id = LayerRequestIDs.process.next(),
              let reports = KeyLightingWire.reports(ids: ids, appearance: appearance, requestID: id) else {
            publish(.unavailable)
            return nil
        }
        guard write(reports, access.device) else {
            publish(.unavailable)
            fail()
            return nil
        }
        if !retiring {
            var receipt: AgentLightReceipt?
            if let entryKey, let position {
                let group = AgentLightReceipt(batch: agentBatch ?? id, key: entryKey, request: id)
                agentBatch = group.batch
                receipt = group
                emit(.agentLight(access.connection, position, group, .sent))
            }
            replies.record(.init(request: LayerRequest(lightingID: id, method: .keys), position: position,
                                 ids: ids, clears: appearance == .clear, agent: receipt))
            cooldown = id
            schedule(.keyLightingReady(connection: access.connection, requestID: id))
            schedule(.keyLightingDeadline(connection: access.connection, requestID: id))
            publish(.sent)
        }
        return id
    }
}

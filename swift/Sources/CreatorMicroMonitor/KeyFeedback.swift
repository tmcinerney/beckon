import BeckonActions
import Combine
import Foundation

/// A held shortcut cannot prove that an app is recording. An unavailable
/// status never masks a physical press. UI and pad use the same colors.
package enum KeyIndicator: Sendable, Equatable {
    case press, shortcut, agent(ActionActivity)

    package static let focusColor: UInt32 = 0x742bff

    package var color: UInt32? {
        switch self {
        case .press: return 0x19cbac
        case .shortcut: return 0xff0000
        case .agent(let value):
            switch value.phase {
            case .running: return 0x4285ff
            case .waiting: return 0xffa518
            case .done: return value.focused ? Self.focusColor : 0x20c873
            case .failed: return 0xf049b5
            case .idle: return value.focused ? Self.focusColor : 0x7a879d
            case .unknown: return nil
            }
        }
    }

    package var label: String {
        switch self {
        case .press: return "Pressed"
        case .shortcut: return "Shortcut held"
        case .agent(let value):
            let state = value.phase.label
            return value.focused ? state + " · Focused in session" : state
        }
    }

    package var brightness: Double {
        if case .agent(let state) = self { return state.focused ? 0.95 : 0.45 }
        return 1
    }

    func physical(mode: KeyLightingMode, transport: Transport, binding: KeyBinding? = nil) -> KeyLightingAppearance? {
        guard mode != .off, var value = light(for: binding) else { return nil }
        if case .agent = self, mode != .agents { return nil }
        if transport == .bluetooth { value.brightness *= 0.25 }
        return .effect(value)
    }
}

/// One sample per reviewed client, only for the active layer. Hidden windows
/// without hardware status lights have no need to wake an agent client.
@MainActor
package final class KeyFeedback: ObservableObject {
    @Published package private(set) var indicators: [PhysicalKey: KeyIndicator] = [:]
    @Published package private(set) var missingStatus = Set<PhysicalKey>()

    private struct SampleKey: Equatable {
        let assignment: PhysicalKey
        let review: UUID
    }
    private var visible = false
    private var sampleKeys: [SampleKey] = []
    private var latest = [ActionReference: ActionActivity]()
    private var sampled = false
    private var polling: Task<Void, Never>?
    private var interval: Task<Void, Error>?
    private var refreshRequested = false
    private var statusAfter: ContinuousClock.Instant?
    private var samplesGeneration = 0
    private var output = KeyLightOutput()

    deinit {
        polling?.cancel()
        interval?.cancel()
    }

    /// An approved action can change which key should be bright. Wake the
    /// existing reader without guessing the new state or starting a second read.
    func refresh(after action: BindingService.Assignment) {
        guard sampleKeys.contains(.init(assignment: action.id, review: action.reviewID)) else { return }
        refreshRequested = true
        interval?.cancel()
    }

    /// Give a new Bluetooth preset a short lead over steady key effects.
    /// This is a coalescing policy, not a measured firmware delay. A physical
    /// press or release still updates immediately during rapid layer changes.
    func layerChanged() {
        statusAfter = .now + .milliseconds(300)
    }

    package func setVisible(_ visible: Bool, on monitor: PadMonitor) {
        self.visible = visible
        update(on: monitor)
    }

    func stop(on monitor: PadMonitor) {
        cancelSampling()
        present([:], missing: [])
        output.clear(on: monitor)
    }

    func update(on monitor: PadMonitor) {
        let session = monitor.session
        guard session.link == .connected, session.control == .ready, !session.capAttributionSuspended,
              let active = session.active, let transport = session.transport, monitor.bindings.enabled,
              monitor.acceptsLiveActions else {
            stop(on: monitor)
            return
        }
        let mode = monitor.layerActionsReady ? monitor.preferences.keyLighting(for: transport) : .off
        let keys = monitor.bindings.active.filter { $0.id.position == active }
        let observed = keys.filter { $0.operation.activitySource != nil }
        schedule((visible || mode == .agents) ? observed : [], on: monitor,
                 transport: transport, agentLights: mode == .agents)

        var next: [PhysicalKey: KeyIndicator] = [:]
        var missing = Set<PhysicalKey>()
        for item in keys {
            if monitor.bindings.heldKey == item.id {
                next[item.id] = .shortcut
            } else if session.isDown(item.id), item.operation.choice.trigger == .tap {
                next[item.id] = .press
            } else if let state = latest[item.target] {
                next[item.id] = .agent(state)
            } else if sampled, item.operation.activitySource != nil {
                missing.insert(item.id)
            }
        }
        present(next, missing: missing)
        output.update(next, mode: mode, transport: transport, on: monitor)
    }

    private func present(_ values: [PhysicalKey: KeyIndicator], missing: Set<PhysicalKey>) {
        if indicators != values { indicators = values }
        if missingStatus != missing { missingStatus = missing }
    }

    private func cancelSampling() {
        guard polling != nil || !sampleKeys.isEmpty else { return }
        samplesGeneration += 1
        polling?.cancel()
        polling = nil
        interval?.cancel()
        interval = nil
        refreshRequested = false
        latest = [:]
        sampled = false
        sampleKeys = []
    }

    private func schedule(_ assignments: [BindingService.Assignment], on monitor: PadMonitor,
                          transport: Transport, agentLights: Bool) {
        let keys = assignments.map { SampleKey(assignment: $0.id, review: $0.reviewID) }
        guard keys != sampleKeys else { return }
        cancelSampling()
        guard !keys.isEmpty else { return }
        sampleKeys = keys
        let generation = samplesGeneration
        let operations = assignments.map(\.operation)
        polling = Task { [weak self, weak monitor, statusAfter] in
            var entering = agentLights && transport == .bluetooth
            if entering, let statusAfter, statusAfter > .now {
                do { try await Task.sleep(until: statusAfter, tolerance: .milliseconds(20)) }
                catch { return }
            }
            while !Task.isCancelled {
                self?.refreshRequested = false
                let status = (try? await ActionActivity.read(operations)) ?? [:]
                guard !Task.isCancelled, self?.samplesGeneration == generation else { return }
                // If the selection changed mid-read, discard that stale sample.
                if self?.refreshRequested == true { continue }
                self?.publish(status, on: monitor)
                guard !Task.isCancelled else { return }
                // An app coming to the front can report only part of its state.
                // Give it one early follow-up before the normal polling interval.
                let incomplete = entering && operations.contains { (status[$0.id]?.phase ?? .unknown) == .unknown }
                entering = false
                let normal: Duration = status.isEmpty ? .seconds(12) : transport == .usb ? .seconds(3) : .seconds(5)
                let wait = Task {
                    try await Task.sleep(for: incomplete ? .milliseconds(450) : normal,
                                         tolerance: .milliseconds(incomplete ? 50 : 350))
                }
                self?.interval = wait
                _ = await wait.result
            }
        }
    }

    private func publish(_ status: [ActionReference: ActionActivity], on monitor: PadMonitor?) {
        guard let monitor else { cancelSampling(); return }
        latest = status
        sampled = true
        update(on: monitor)
    }
}

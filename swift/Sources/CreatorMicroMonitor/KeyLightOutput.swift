/// Diff only the colors requested on this connection. The device queue checks
/// actual authorization, contact membership and revision before touching HID.
@MainActor
struct KeyLightOutput {
    private struct Sent {
        let intent: LayerIntent
        let statusRetry: LayerIntent?
        let color: KeyLightingAppearance

        func cancel() {
            intent.cancel()
            statusRetry?.cancel()
        }
    }
    private var pending = [PhysicalKey: Sent]()
    private var connection: UInt64?

    mutating func clear(on monitor: PadMonitor) {
        for sent in pending.values { sent.cancel() }
        if let connection, !pending.isEmpty {
            monitor.listener.source?.clearKeyLighting(connection: connection)
        }
        pending.removeAll()
        connection = nil
    }

    mutating func update(_ indicators: [PhysicalKey: KeyIndicator], mode: KeyLightingMode,
                         transport: Transport, on monitor: PadMonitor) {
        guard monitor.layerActionsReady, let snapshot = monitor.snapshot, let revision = monitor.settingsRevision,
              let token = monitor.session.connectionToken, let layout = monitor.session.layout,
              let source = monitor.listener.source else {
            clear(on: monitor)
            return
        }
        if connection != token { clear(on: monitor) }
        connection = token
        for key in Set(pending.keys).union(indicators.keys).sorted(by: { $0.number < $1.number }) {
            let appearance = indicators[key]?.physical(mode: mode, transport: transport,
                                                       binding: monitor.preferences.binding(for: key)) ?? .clear
            let previous = pending[key]
            guard (previous?.color ?? .clear) != appearance else { continue }
            previous?.cancel()
            let intent = LayerIntent()
            var purpose = KeyLightingSelection.Purpose.interaction
            if case .agent = indicators[key], appearance != .clear {
                purpose = previous == nil ? .agentEntry : .agentChange
            }
            let retry = transport == .bluetooth && purpose == .agentEntry ? LayerIntent() : nil
            pending[key] = appearance == .clear ? nil : Sent(intent: intent, statusRetry: retry, color: appearance)
            source.setKeyLighting(KeyLightingSelection(
                position: key.position, connection: token, layoutRevision: layout.revision,
                keys: monitor.preferences.members(of: key.number), appearance: appearance,
                store: monitor.files.store, snapshot: snapshot, settingsRevision: revision,
                intent: intent, purpose: purpose, statusRetry: retry))
        }
    }
}

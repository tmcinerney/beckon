import Foundation

enum Message: Sendable {
    case preferencesChanged(UInt64)
    case link(PadLink)
    case power(UInt64, PadPower?)
    case glow(UInt64, LayerPosition, GlowStatus)
    case keyLighting(UInt64, LayerPosition, KeyLightReport)
    case keyLightingHistory(UInt64, LayerPosition, KeyLightReport)
    case agentLight(UInt64, LayerPosition, AgentLightReceipt, GlowStatus)
    case connected(UInt64, Transport, Result<InputLayout, InputLayout.Problem>)
    case activity(UInt64, PadEvent?, Int, LayerControl, Bool, source: ConfirmedLayerChange.Source? = nil)
}

protocol PadFeed: AnyObject {
    @MainActor func fingerprint(connection: UInt64) async -> PadFingerprint?
    @MainActor func stop(whenDrained done: @escaping @MainActor @Sendable () -> Void)
    @MainActor func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool
    func select(_ request: LayerSelection)
    func preview(_ request: GlowSelection)
    func setKeyLighting(_ request: KeyLightingSelection)
    func clearKeyLighting(connection: UInt64)
}

extension PadFeed {
    @MainActor func fingerprint(connection: UInt64) async -> PadFingerprint? { nil }
    @MainActor func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool { false }
    func preview(_ request: GlowSelection) {}
    func setKeyLighting(_ request: KeyLightingSelection) {}
    func clearKeyLighting(connection: UInt64) {}

    // Synchronous feeds have no driver callbacks to drain.
    @MainActor func stop(whenDrained done: @escaping @MainActor @Sendable () -> Void) { done() }
}

/// The listener stays retired until IOKit releases its callback context.
/// Only the most recent Start survives while a previous run drains.
@MainActor
final class ListeningLifecycle {
    typealias Factory = (@escaping @Sendable (Message) -> Void) -> PadFeed
    typealias Receiver = @MainActor @Sendable (Message) -> Void
    private let makeSource: Factory
    private(set) var source: PadFeed?
    private var generation: UInt64 = 0
    private var draining = false
    private var next: Receiver?
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var canStart: Bool { !closed && source == nil && next == nil }

    init(makeSource: @escaping Factory) { self.makeSource = makeSource }

    func start(_ receive: @escaping Receiver) {
        guard canStart else { return }
        guard !draining else { next = receive; return }
        generation += 1
        let run = generation
        let deliver: Receiver = { [weak self] message in
            guard let self, self.generation == run, self.source != nil else { return }
            receive(message)
        }
        source = makeSource { message in
            DispatchQueue.main.async { deliver(message) }
        }
    }

    func stop() {
        next = nil
        guard let source else { return }
        self.source = nil
        generation += 1
        let retired = generation
        draining = true
        source.stop { [weak self] in
            guard let self, self.generation == retired, self.draining else { return }
            self.draining = false
            if let next = self.next {
                self.next = nil
                self.start(next)
            }
            let pending = self.waiters
            self.waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    func shutdown() async {
        closed = true
        stop()
        if draining {
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}

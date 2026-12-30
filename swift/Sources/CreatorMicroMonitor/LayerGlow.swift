import Foundation

/// Device is passive. The other modes use Input's in-memory lighting preview
/// for the current layer only. The firmware retains its saved configuration.
package enum GlowMode: String, Codable, Sendable, CaseIterable {
    case device, saved, dim
}

package enum GlowStatus: Equatable, Sendable {
    case sent, accepted, rejected, unavailable, unconfirmed
}

struct GlowSelection: Sendable {
    let position: LayerPosition
    let connection: UInt64
    let transport: Transport
    let store: PadPreferenceStore
    let snapshot: PadPreferenceStore.Snapshot
    let revision: UInt64
    let intent = LayerIntent()
}

/// A closed schema, never a pass-through of arbitrary Input file content.
struct LayerGlow: Encodable {
    private struct Zone: Encodable {
        let effect: String
        let color: UInt32
        let brightness: Double
        let speed: Double
        let magic: Double

        init?(_ zone: PadLightingZone, limit: Double) {
            switch zone {
            case .unknown: return nil
            case .off:
                effect = "off"
                color = 0
                brightness = 0
                speed = 0.5
                magic = 0.5
            case .effect(let value):
                guard let rate = value.speed, let parameter = value.magic,
                      (0...1).contains(value.brightness), (0...1).contains(rate),
                      (0...1).contains(parameter), value.color <= 0xff_ffff else { return nil }
                effect = value.mode.rawValue
                color = value.color
                brightness = min(value.brightness, limit)
                speed = rate
                magic = parameter
            }
        }
    }

    private struct Preset: Encodable {
        let backlight: Zone
        let underglow: Zone
    }

    private let id: Int
    private let method: String
    private let params: Preset

    init?(_ lighting: PadSavedLighting, mode: GlowMode, request: LayerRequest) {
        let limit = mode == .dim ? 0.25 : 1
        guard request.lightingMethod == .preview, (1...LayerRequestIDs.maximum).contains(request.id),
              mode != .device, let keys = Zone(lighting.backlight, limit: limit),
              let ring = Zone(lighting.underglow, limit: limit) else { return nil }
        id = request.id
        method = request.method
        params = Preset(backlight: keys, underglow: ring)
    }

    func reports() -> [[UInt8]]? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return nil }
        return OutboundRPC.reports(for: data, maximumReports: 8)
    }
}

/// Keeps the delay and device intent together. A new layer or a pause
/// invalidates both, even if the callback queue already has the request.
@MainActor
final class LayerLighting {
    private(set) var job: Task<Void, Never>?
    private var intent: LayerIntent?

    deinit {
        job?.cancel()
        intent?.cancel()
    }

    func cancel() {
        job?.cancel()
        job = nil
        intent?.cancel()
        intent = nil
    }

    func schedule(_ change: ConfirmedLayerChange, on monitor: PadMonitor) {
        cancel()
        guard let transport = monitor.session.transport, monitor.preferences.glow(for: transport) != .device,
              let token = monitor.session.connectionToken, let snapshot = monitor.snapshot,
              let revision = monitor.settingsRevision else { return }
        let request = GlowSelection(position: change.review.position, connection: token, transport: transport,
                                    store: monitor.files.store, snapshot: snapshot, revision: revision)
        intent = request.intent
        job = Task { [weak self, weak monitor] in
            // Rapid sensor cycling should not flash intermediate presets.
            if change.source == .sensor {
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            }
            guard !Task.isCancelled, self?.intent === request.intent, let monitor,
                  monitor.layerActionsReady, monitor.mappingReview == change.review else { return }
            monitor.listener.source?.preview(request)
        }
    }
}

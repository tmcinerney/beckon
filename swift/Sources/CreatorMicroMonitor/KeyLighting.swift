import Foundation

/// A firmware reply confirms receipt of a request, never visible light.
package struct KeyLightReport: Equatable, Sendable {
    package let restoring: Bool
    package let count: Int
    package let status: GlowStatus
}

enum KeyLightingAppearance: Equatable, Sendable {
    case effect(BindingLight)
    case clear

    static func solid(color: UInt32, brightness: Double) -> Self {
        .effect(BindingLight(color: color, brightness: brightness))
    }
}

struct KeyLightingSelection: Sendable {
    enum Purpose: Sendable { case interaction, agentEntry, agentChange }
    let position: LayerPosition
    let connection: UInt64
    let layoutRevision: String
    let keys: [Int]
    let appearance: KeyLightingAppearance
    let store: PadPreferenceStore
    let snapshot: PadPreferenceStore.Snapshot
    let settingsRevision: UInt64
    let intent: LayerIntent
    var purpose: Purpose = .interaction
    var agentStatus: Bool { purpose != .interaction }
    /// One separately cancellable admission for an unconfirmed initial
    /// Bluetooth agent light. A press, held shortcut or clear never has one.
    var statusRetry: LayerIntent?
}

/// A delayed timer for an earlier colour cannot admit a newer one.
enum AgentLightWait: Sendable, Equatable {
    case reply(Int)
    case spacing(Int)
}

/// Resolve distinct API routes in the reviewed physical layout. An action ID
/// can also appear on another layer, so clear applied IDs before reusing them.
struct KeyLightingGroup: Hashable {
    let keys: [Int]
    let ids: [Int]

    init?(keys: [Int], in layer: PadLayer) {
        let keys = keys.sorted()
        guard let first = keys.first, keys.count == 1 ||
                (keys.count == 2 && KeyPair(first, keys[1]) != nil) else { return nil }
        let ids = keys.compactMap { number -> Int? in
            guard layer.rehearsalEligibility(for: number) == .eligible,
                  let route = layer.observedRoute(for: number),
                  let id = Int(route.dropFirst(3)), KeyLightingWire.actionIDs.contains(id) else { return nil }
            return id
        }
        guard ids.count == keys.count, Set(ids).count == ids.count else { return nil }
        self.keys = keys
        self.ids = ids.sorted()
    }
}

/// The installed Input SDK uses this command and grouped IDs for API Smart
/// Actions. The 0.7.0 firmware notes document `e: 0` alone as restoration.
/// https://github.com/uygar/unofficial-worklouder/blob/c12a6e78c8aa03035a6ccccb2681205b931bc3ee/notes/config-and-commands.md#kbsargb-both
enum KeyLightingWire {
    static let method = LayerRequest.LightingMethod.keys.rawValue
    static let actionIDs = 1...0x00ff_ffff

    private struct Command: Encodable {
        let method = KeyLightingWire.method
        let id: Int
        let params: Parameters
    }

    private struct Parameters: Encodable {
        let sa: [Int]
        let c: UInt32?
        let b: Double?
        let e: Int
        var s: Double?
    }

    static func reports(ids: [Int], appearance: KeyLightingAppearance, requestID: Int) -> [[UInt8]]? {
        guard !ids.isEmpty, ids.count <= KeypadGeometry.keyNumbers.count, Set(ids).count == ids.count,
              ids.allSatisfy(actionIDs.contains), (1...LayerRequestIDs.maximum).contains(requestID) else { return nil }
        let parameters: Parameters
        switch appearance {
        case .effect(let light):
            guard (1...2).contains(ids.count), light.valid, light.effect != .off else { return nil }
            parameters = Parameters(sa: ids, c: light.color, b: light.brightness, e: light.effect.wireValue,
                                    s: light.effect.animated ? light.speed : nil)
        case .clear:
            parameters = Parameters(sa: ids, c: nil, b: nil, e: 0)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let body = try? encoder.encode(Command(id: requestID, params: parameters)) else { return nil }
        return OutboundRPC.reports(for: body, maximumReports: 4)
    }
}

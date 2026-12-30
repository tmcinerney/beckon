import Foundation

/// A reply must belong to an outstanding request before it reaches the session.
package enum PadEvent: Equatable, Sendable {
    case layer(LayerPosition)
    case edge(route: String, down: Bool)
    case invalidLayer
    case reply(LayerReply)
}

struct WireDecoder {
    private var assembler = MessageReassembler()
    private var requestsAtStart: [LayerRequest] = []
    private var fragmentStarted: TimeInterval?
    private(set) var damaged = false

    /// A missing suffix can swallow all subsequent releases as nested JSON.
    /// A stream that has lost framing must be reopened, never scanned for keys.
    func expired(at uptime: TimeInterval) -> Bool {
        guard let fragmentStarted else { return false }
        return uptime - fragmentStarted >= 2
    }

    mutating func receive(_ bytes: [UInt8], reportID: UInt32, pending: LayerRequest? = nil,
                          keyLighting: [LayerRequest] = []) -> [PadEvent] {
        damaged = false
        guard reportID == Report.id else { return [] }
        let frameBytes = bytes.first == Report.id ? bytes : [Report.id] + bytes
        // Unknown or diagnostic channels do not disturb RPC framing.
        if frameBytes.count >= 2, frameBytes[1] != Report.Channel.rpc.rawValue { return [] }
        guard frameBytes.count <= Report.size, let frame = Report.Frame(report: frameBytes) else {
            damaged = true
            fragmentStarted = nil
            assembler.reset()
            return []
        }
        // A fragmented reply must belong to the same outstanding request from
        // its first byte. Any subsequent object starts in this report.
        let pending = (pending.map { [$0] } ?? []) + keyLighting
        if assembler.isEmpty { requestsAtStart = pending }
        let messages = assembler.append(frame.payload)
        if assembler.isEmpty {
            fragmentStarted = nil
        } else if fragmentStarted == nil || !messages.isEmpty {
            fragmentStarted = ProcessInfo.processInfo.systemUptime
        }
        if assembler.overflowed { damaged = true; return [] }
        let events: [PadEvent] = messages.compactMap { bytes in
            defer { requestsAtStart = pending }
            let data = Data(bytes)
            if let event = Self.decode(data, pending: pending.filter(requestsAtStart.contains)) { return event }
            // Unknown methods and stale replies are normal. A malformed edge
            // or a broken object could instead have been the final release.
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                damaged = true
                return nil
            }
            if let name = object["m"] as? String, name == "kb.sa" || name == "v.oai.hid" {
                damaged = true
            }
            return nil
        }
        return damaged ? [] : events
    }

    static func decode(_ data: Data, pending: LayerRequest?) -> PadEvent? {
        decode(data, pending: pending.map { [$0] } ?? [])
    }

    private static func decode(_ data: Data, pending requests: [LayerRequest]) -> PadEvent? {
        guard let message = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
        switch message {
        case .notification(let event): return event
        case let .reply(id, method, reply):
            guard let pending = requests.first(where: { $0.id == id }),
                  method == nil || method == pending.method else { return nil }
            switch reply {
            case .acknowledged where pending.layer == nil && !pending.isLighting,
                 .status where pending.layer != nil || pending.isLighting: return nil
            default: return .reply(reply)
            }
        case .ignored: return nil
        }
    }

    private enum Envelope: Decodable {
        case notification(PadEvent)
        case reply(Int, String?, LayerReply)
        case ignored

        private enum Key: String, CodingKey {
            case m, p, id, method, params, error, result
            case status, ok, profile_index, layer_index, code, battery, is_charging
        }

        private struct Selector: Decodable { let p, l: UInt16 }
        private struct SmartAction: Decodable { let sa, act: Int }
        private struct VendorKey: Decodable { let k: String; let act: Int }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            if fields.contains(.m) { self = try Self.notification(from: fields) }
            else { self = try Self.reply(from: fields) }
        }

        private static func notification(from fields: KeyedDecodingContainer<Key>) throws -> Self {
            let name = try fields.decode(String.self, forKey: .m)
            // A malformed selector is evidence that our last position is unsafe.
            guard !fields.contains(.id), !fields.contains(.result), !fields.contains(.error),
                  !fields.contains(.method), !fields.contains(.params)
            else { return name == "kb.pl" ? .notification(.invalidLayer) : .ignored }
            switch name {
            case "kb.pl":
                guard let p = try? fields.decode(Selector.self, forKey: .p), p.l > 0 else {
                    return .notification(.invalidLayer)
                }
                return .notification(.layer(LayerPosition(profile: Int(p.p), layer: Int(p.l))))
            case "kb.sa":
                let p = try fields.decode(SmartAction.self, forKey: .p)
                guard p.sa >= 0, p.act == 0 || p.act == 1 else { return .ignored }
                return .notification(.edge(route: "SA_\(p.sa)", down: p.act == 1))
            case "v.oai.hid":
                let p = try fields.decode(VendorKey.self, forKey: .p)
                guard (1...12).contains(p.k.utf8.count), p.act == 0 || p.act == 1,
                      p.k.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") })
                else { return .ignored }
                return .notification(.edge(route: "KV_OAI_" + p.k, down: p.act == 1))
            default: return .ignored
            }
        }

        private static func reply(from fields: KeyedDecodingContainer<Key>) throws -> Self {
            guard !fields.contains(.p), !fields.contains(.params),
                  fields.contains(.result) != fields.contains(.error) else { return .ignored }
            let id = try fields.decode(Int.self, forKey: .id)
            let method = fields.contains(.method) ? try fields.decode(String.self, forKey: .method) : nil
            if fields.contains(.error) {
                let error = try fields.nestedContainer(keyedBy: Key.self, forKey: .error)
                _ = try error.decode(Int.self, forKey: .code)
                return .reply(id, method, .rejected(id))
            }

            let result = try fields.nestedContainer(keyedBy: Key.self, forKey: .result)
            if result.contains(.status) {
                switch try result.decode(String.self, forKey: .status) {
                case "error", "unsupported": return .reply(id, method, .rejected(id))
                case "ok": break
                default: return .ignored
                }
            }
            if result.contains(.ok), try result.decode(Int.self, forKey: .ok) != 1 { return .ignored }
            if result.contains(.layer_index) || result.contains(.profile_index) {
                let layer = try result.decode(UInt16.self, forKey: .layer_index)
                let profile = try result.decode(UInt16.self, forKey: .profile_index)
                guard layer > 0 else { return .ignored }
                let position = LayerPosition(profile: Int(profile), layer: Int(layer))
                let power = PadPower(percent: try? result.decode(Int.self, forKey: .battery),
                                     charging: try? result.decode(Bool.self, forKey: .is_charging))
                return .reply(id, method, .status(id, position, power: power))
            }
            if !result.contains(.ok) && !result.contains(.status) {
                // The pad also acknowledges kb.sa.rgb with an empty result.
                // Decoding all keys matters: the typed container hides unknown
                // fields. Require the echoed method and match the ID upstream.
                guard method == LayerRequest.LightingMethod.keys.rawValue,
                      try fields.nestedContainer(keyedBy: JSONField.self, forKey: .result).allKeys.isEmpty
                else { return .ignored }
            }
            return .reply(id, method, .acknowledged(id))
        }
    }
}

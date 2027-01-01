import CoreFoundation
import Foundation

/// An independent peer for the subset of Creator Micro 2 firmware 0.7 used by
/// the preview. Do not use the app's frame, request, layout or decoding types
/// here. See DEVICE-CHECKS.md for evidence and simulation boundaries.
struct PadFirmware: Sendable {
    enum Fault: Sendable {
        case refuse, loseReply, delayReply, acknowledgeOnly, acknowledgeWithoutApplying
    }

    enum Invalid: Error, Equatable {
        case frame, padding, delimiter, command, id, selector, keyLight, preset
    }

    struct Zone: Decodable, Equatable, Sendable {
        let effect: String
        let color: Int
        let brightness: Double
        let speed: Double
        let magic: Double

        var valid: Bool {
            ["off", "solid", "breath", "gradient", "rainbow", "snake"].contains(effect) &&
                (0...0xffffff).contains(color) && [brightness, speed, magic].allSatisfy { (0...1).contains($0) }
        }
    }

    struct Preset: Decodable, Equatable, Sendable {
        let underglow, backlight: Zone
    }

    struct Light: Equatable, Sendable {
        let color: Int
        let brightness: Double
        var effect = 1
        var speed: Double?
    }

    enum Command: Equatable, Sendable {
        case status
        case select(Int)
        case keys([Int], Light?)
        case preview(Preset)
    }

    private(set) var layer: Int
    private(set) var lights = [Int: Light]()
    // A possible idle state observed on Bluetooth. Accepted colours can be
    // retained while LED output is dark. There is no measured idle timeout.
    var lightsIdle = false
    private(set) var preset: Preset?
    private(set) var commands = [Command]()
    private(set) var writes = 0
    private var seen = Set<Int>()
    private var pending = [UInt8]()
    var incomplete: Bool { !pending.isEmpty }
    var nextFault: Fault?
    // Model a layer transition accepting a write at the transport while
    // ignoring the first key colours. The real pad has no LED readback.
    var lostPaints = 0
    // Synthetic timing. An acknowledgement alone cannot show whether
    // an in-progress layer preset will overwrite an early key color.
    var presetDuration: Duration = .zero
    private var loadingUntil: ContinuousClock.Instant?
    private var delayed = [String]()

    mutating func deliverLate() -> [String] {
        defer { delayed.removeAll() }
        return delayed
    }

    init(layer: Int) { self.layer = layer }

    // Physical positions in the reduced reference layout, never taken from
    // the mapping Beckon believes it has loaded. Other keys are out of scope.
    func route(for key: Int) -> Int? {
        switch (layer, key) {
        case (1, 1): 24
        case (1...2, 11...12): key + 12
        case (2, 1...6): key + 16
        case (3, 1...6): key + 24
        case (4, 1...6): key + 34
        default: nil
        }
    }

    var keyLights: [Int: Light] {
        guard !lightsIdle else { return [:] }
        var visible = [Int: Light]()
        for key in 1...13 {
            if let id = route(for: key) { visible[key] = lights[id] }
        }
        return visible
    }

    var deviceRingVisible: Bool { !lightsIdle && preset == nil }

    mutating func loadPreset() {
        loadingUntil = presetDuration > .zero ? .now + presetDuration : nil
    }

    mutating func sensor(_ destination: Int) -> String {
        layer = destination
        loadPreset()
        return #"{"m":"kb.pl","p":{"p":0,"l":\#(layer)}}"#
    }

    /// A cable loss interrupts partial requests. Do not assume that a change
    /// of transport, layer or host clears a previously applied LED override.
    mutating func disconnect() {
        pending.removeAll()
        delayed.removeAll()
        nextFault = nil
        loadingUntil = nil
        lostPaints = 0
    }

    /// A write is a 64-byte report. A command can span several reports.
    /// A successful write is separate from a command reply or a notification.
    mutating func write(_ frame: [UInt8]) throws -> [String] {
        guard frame.count == 64, frame[0] == 6, frame[1] == 2,
              (1...61).contains(frame[2]) else { throw Invalid.frame }
        writes += 1
        let end = 3 + Int(frame[2])
        guard frame[end...].allSatisfy({ $0 == 0 }) else { throw Invalid.padding }
        pending += frame[3..<end]
        guard pending.starts(with: [13, 10]), pending.count <= 8 * 61 else { throw Invalid.delimiter }
        guard pending.suffix(2) == [13, 10] else { return [] }
        defer { pending.removeAll(keepingCapacity: true) }
        let body = Data(pending.dropFirst(2).dropLast(2))
        guard !body.contains(13), !body.contains(10),
              let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let method = object["method"] as? String else { throw Invalid.command }
        guard let id = number(object["id"]) as? Int, (1...Int(Int32.max)).contains(id),
              seen.insert(id).inserted else { throw Invalid.id }
        let command = try parse(method, object)
        commands.append(command)
        if case .keys(_, .some) = command, lostPaints > 0 {
            lostPaints -= 1
            return []
        }
        let fault = nextFault
        nextFault = nil
        if fault == .refuse {
            return [#"{"id":\#(id),"error":{"code":-32602}}"#]
        }
        let ok: String
        if case .keys = command {
            // Input's key-light replies include the method and an empty result.
            ok = #"{"result":{},"id":\#(id),"method":"kb.sa.rgb"}"#
        } else {
            ok = #"{"id":\#(id),"result":{"status":"ok"}}"#
        }
        if fault == .acknowledgeWithoutApplying { return [ok] }
        var replies = [ok]
        switch command {
        case .status:
            replies = [#"{"id":\#(id),"result":{"battery":87,"is_charging":false,"profile_index":0,"layer_index":\#(layer),"version":"0.7.0","name":"Creator Micro 2"}}"#]
        case .select(let destination):
            let changed = sensor(destination)
            if fault != .acknowledgeOnly { replies.append(changed) }
        case .keys(let ids, let light):
            if light != nil, let loadingUntil, ContinuousClock.now < loadingUntil { break }
            for key in ids { lights[key] = light }
        case .preview(let saved):
            preset = saved
        }
        if fault == .delayReply {
            delayed += replies
            return []
        }
        return fault == .loseReply ? [] : replies
    }

    // JSONSerialization bridges true and false to NSNumber. Treating them
    // as 1 or 0 would silently accept a malformed layer, color or effect.
    private func number(_ value: Any?) -> NSNumber? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n
    }

    private func parse(_ method: String, _ object: [String: Any]) throws -> Command {
        if method == "device.status", object.count == 2 { return .status }
        guard object.count == 3, let p = object["params"] as? [String: Any] else { throw Invalid.command }
        switch method {
        case "kb.pl.set":
            // The simulated profile has five positions, unrelated to layer IDs.
            guard p.count == 1, let value = number(p["l"]) as? Int, (1...5).contains(value) else { throw Invalid.selector }
            return .select(value)
        case "kb.sa.rgb":
            guard let entries = p["sa"] as? [Any], (1...13).contains(entries.count) else { throw Invalid.keyLight }
            let keys = entries.compactMap { number($0) as? Int }
            guard keys.count == entries.count,
                  keys.allSatisfy({ (1...0xffffff).contains($0) }),
                  Set(keys).count == keys.count, let effect = number(p["e"]) as? Int else { throw Invalid.keyLight }
            if effect == 0, p.count == 2 { return .keys(keys, nil) }
            let speed = number(p["s"]) as? Double
            let valid = effect == 1 ? p.count == 4 :
                [3, 4, 6].contains(effect) && p.count == 5 && speed.map { (0...1).contains($0) } == true
            guard valid, keys.count <= 2,
                  let color = number(p["c"]) as? Int, (0...0xffffff).contains(color),
                  let value = number(p["b"]) as? Double, (0...1).contains(value) else { throw Invalid.keyLight }
            return .keys(keys, Light(color: color, brightness: value, effect: effect, speed: speed))
        case "lights.preview":
            let data = try JSONSerialization.data(withJSONObject: p)
            guard p.count == 2, let zones = try? JSONDecoder().decode(Preset.self, from: data),
                  zones.underglow.valid, zones.backlight.valid else { throw Invalid.preset }
            return .preview(zones)
        default:
            // In particular there is no simulated filesystem or mapping write.
            throw Invalid.command
        }
    }
}

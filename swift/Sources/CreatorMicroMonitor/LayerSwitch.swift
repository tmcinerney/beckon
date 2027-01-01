import os

/// The pad echoes only the numeric ID. Share the sequence across all connections
/// in this process and keep both requests within one report, even at the limit.
struct LayerRequestIDs: Sendable {
    static let process = LayerRequestIDs()
    static let maximum = Int(Int32.max)
    private let last: OSAllocatedUnfairLock<Int>

    init(last: Int = 0) {
        self.last = OSAllocatedUnfairLock(initialState: last)
    }

    func next() -> Int? {
        last.withLock { value in
            guard value >= 0, value < Self.maximum else { return nil }
            value += 1
            return value
        }
    }
}

/// A menu selection changes only the current profile's running layer.
/// An acknowledgement alone never establishes the pad's position.
package enum LayerControl: Equatable, Sendable {
    package enum Origin: Equatable, Sendable { case picker, step, application }

    case browseOnly, layoutChanged, reading, ready
    case changing(LayerPosition, origin: Origin = .picker)
    case unconfirmed, different, rejected

    package var selectable: Bool {
        switch self {
        case .ready, .different, .rejected: return true
        default: return false
        }
    }
}

/// Reply matching uses one process-wide ID space for selection, status and lighting.
/// A lighting preview has its own bounded multi-report encoder.
struct LayerRequest: Equatable, Sendable {
    let id: Int
    let layer: Int?
    enum LightingMethod: String, Sendable {
        case preview = "lights.preview"
        case keys = "kb.sa.rgb"
    }

    let lightingMethod: LightingMethod?
    var isLighting: Bool { lightingMethod != nil }

    init(id: Int, layer: Int?) {
        self.id = id
        self.layer = layer
        lightingMethod = nil
    }

    init(lightingID: Int, method: LightingMethod = .preview) {
        id = lightingID
        layer = nil
        lightingMethod = method
    }

    var method: String {
        if let lightingMethod { return lightingMethod.rawValue }
        return layer == nil ? "device.status" : "kb.pl.set"
    }

    func report() -> [UInt8]? {
        guard !isLighting, (1...LayerRequestIDs.maximum).contains(id) else { return nil }
        var body = "{\"method\":\"\(method)\",\"id\":\(id)"
        if let layer {
            guard KeypadGeometry.liveLayers.contains(layer) else { return nil }
            body += ",\"params\":{\"l\":\(layer)}"
        }
        return OutboundRPC.reports(for: (body + "}").utf8, maximumReports: 1)?.first
    }
}

package enum LayerReply: Equatable, Sendable {
    case rejected(Int)
    case acknowledged(Int)
    case status(Int, LayerPosition, power: PadPower? = nil)
}

/// Lives on the same serial queue as the HID callbacks.
/// DeviceSession verifies controller ownership and layout freshness before writing.
struct LayerSwitch {
    private(set) var control: LayerControl = .browseOnly
    private(set) var pending: LayerRequest?
    private(set) var active: LayerPosition?
    private(set) var down = Set<String>()
    private var acknowledged = false
    private var layout: InputLayout?
    private let ids: LayerRequestIDs
    private enum Recovery { case normal, needsStatus, requested }
    private var recovery: Recovery = .normal

    init(ids: LayerRequestIDs = .process, holding: Set<String> = []) {
        self.ids = ids
        self.down = holding
    }

    mutating func invalidateLayout() {
        layout = nil
        active = nil
        pending = nil
        control = .layoutChanged
    }

    mutating func start(_ layout: InputLayout) {
        self.layout = layout
        control = .reading
        issue()
    }

    mutating func select(_ position: LayerPosition, from displayed: LayerPosition,
                         origin: LayerControl.Origin = .picker) {
        guard let layout, control.selectable, pending == nil, down.isEmpty,
              let active, active == displayed, active.profile == position.profile,
              active != position, layout[active] != nil, layout[position] != nil,
              KeypadGeometry.liveLayers.contains(position.layer) else { return }
        // Preserve the cause of the admitted write through the optional status readback.
        control = .changing(position, origin: origin)
        issue(layer: position.layer)
    }

    /// After a malformed selector, allow only one fresh read. If that also loses
    /// continuity, require a reload instead of polling on every sensor packet.
    mutating func refreshStatus() {
        guard recovery == .needsStatus, control == .unconfirmed, layout != nil, pending == nil else { return }
        recovery = .requested
        control = .reading
        issue()
    }

    @discardableResult
    private mutating func issue(layer: Int? = nil) -> PadEvent? {
        guard let id = ids.next() else {
            layout = nil
            return failed()
        }
        acknowledged = false
        pending = LayerRequest(id: id, layer: layer)
        return nil
    }

    /// Never resend a layer change. If it had no notification, ask for the position once.
    mutating func expired(_ request: LayerRequest) -> PadEvent? {
        guard request == pending else { return nil }
        if request.layer != nil { return issue() }
        return failed()
    }

    mutating func failed() -> PadEvent? {
        let uncertain: Bool
        if case .changing = control { uncertain = true } else { uncertain = false }
        pending = nil
        control = .unconfirmed
        if uncertain { active = nil; return .invalidLayer }
        return nil
    }

    /// Return only observations the window can trust. A physical change supersedes
    /// an older status request. Unknown or late replies cannot move the highlight.
    mutating func consume(_ event: PadEvent) -> PadEvent? {
        switch event {
        case .edge(let route, let pressed):
            if pressed { down.insert(route) } else { down.remove(route) }
            return event
        case .layer(let position) where recovery == .normal && KeypadGeometry.liveLayers.contains(position.layer):
            return observed(position)
        case .layer, .invalidLayer:
            if recovery == .normal { recovery = .needsStatus }
            active = nil
            pending = nil
            if layout != nil { control = .unconfirmed }
            return .invalidLayer
        case .reply(let reply):
            guard let pending, !acknowledged else { return nil }
            switch reply {
            case .status(let id, let position, _) where id == pending.id && pending.layer == nil:
                // An unsupported position cannot complete recovery or confirm a pending selection.
                guard KeypadGeometry.liveLayers.contains(position.layer) else { return failed() }
                recovery = .normal
                return observed(position)
            case .rejected(let id) where id == pending.id:
                guard pending.layer != nil else { return failed() }
                self.pending = nil
                control = .rejected
            case .acknowledged(let id) where id == pending.id && pending.layer != nil:
                // Stop accepting replies to this ID, but keep the timeout for one status readback.
                acknowledged = true
            default: break
            }
            return nil
        }
    }

    private mutating func observed(_ position: LayerPosition) -> PadEvent {
        pending = nil
        // A selector can cancel attribution, but only a release or a new connection ends a raw hold.
        active = position
        if let layout {
            if layout[position] == nil {
                control = .unconfirmed
            } else if case .changing(let wanted, _) = control, wanted != position {
                control = .different
            } else {
                control = .ready
            }
        }
        return .layer(position)
    }
}

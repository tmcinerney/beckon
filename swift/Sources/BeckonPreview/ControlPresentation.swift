import Foundation
import CreatorMicroMonitor

typealias Control = PadControl

/// Where the user changes a saved assignment, independent of the pad's connection.
enum AssignmentOwner: String {
    case input = "Managed by Input"
    case chatGPT = "Managed by ChatGPT Micro"
    case integration = "Managed by the device integration"
    case mixed = "Managed by Input and the device integration"

    static func forBindings(_ bindings: [PadBinding]) -> Self? {
        guard !bindings.isEmpty else { return nil }
        guard bindings.contains(where: { $0.kind == .vendorIntegration }) else { return .input }
        return bindings.allSatisfy { $0.kind == .vendorIntegration } ? .integration : .mixed
    }
}

extension PadControl {
    var title: String {
        switch self {
        case .key(let i): return "Key \(i)"
        case .dial: return "Encoder"
        case .stick: return "Joystick"
        case .sensor: return "Layer sensor"
        }
    }

    var symbol: String {
        switch self {
        case .dial: return "dial.low"
        case .stick: return "move.3d"
        case .sensor: return "square.3.layers.3d"
        case .key(let number): return "\(number).square"
        }
    }

    func key(on layer: LayerPosition) -> PhysicalKey? {
        guard case let .key(number) = self else { return nil }
        return PhysicalKey(position: layer, number: number)
    }
}

/// The saved assignment, key face and accessibility wording share one resolution.
struct ControlLayoutPresentation {
    let faces: [ControlPresentation]
    let caps: [KeyPair]
    private let layer: PadLayer?
    private let trackingPaused: Bool
    var lighting: PadSavedLighting? { layer?.lighting }

    init(layer: PadLayer?, caps: [KeyPair], trackingPaused: Bool = false) {
        self.layer = layer
        self.caps = caps
        self.trackingPaused = trackingPaused
        faces = KeypadGeometry.slots.enumerated().compactMap { slot, control in
            let pair = if case .key(let number) = control {
                caps.first { $0.contains(number) }
            } else {
                nil as KeyPair?
            }
            if let pair, control != .key(pair.first) { return nil }
            return ControlPresentation(control, layer: layer, slot: slot, pair: pair, trackingPaused: trackingPaused)
        }
    }

    subscript(selection: Control) -> ControlPresentation {
        faces.first { $0.contains(selection) } ??
            ControlPresentation(selection, layer: layer, trackingPaused: trackingPaused)
    }
}

struct ControlPresentation: Identifiable {
    struct Member: Identifiable {
        let id: Int
        let name: String
        let detail: String
        let hint: VendorLegend?
        let code: String
        let face: KeyLegend

        init(number: Int, binding: PadBinding) {
            id = number
            code = binding.code
            hint = VendorLegend([binding])
            if let hint {
                name = hint.name
                detail = hint.detail
                face = KeyLegend(hint.title, hint.symbol)
            } else {
                name = binding.controlName
                detail = binding.detail
                face = KeyLegend(binding: binding)
            }
        }
    }

    let id: Control
    let slot: Int
    let pair: KeyPair?
    let members: [Member]
    let owner: AssignmentOwner?
    let title: String
    let inspectionTitle: String
    let legends: [KeyLegend]
    let name: String
    let detail: String
    private let spokenAssignment: String
    let eligibility: RehearsalEligibility?
    let canObserve: Bool
    let trackingPaused: Bool

    init(_ control: Control, layer: PadLayer?, slot: Int = 0, pair: KeyPair? = nil, trackingPaused: Bool = false) {
        id = control
        self.slot = slot
        self.pair = pair
        self.trackingPaused = trackingPaused
        title = pair.map { "Keys \($0.first) and \($0.second)" } ?? control.title
        inspectionTitle = pair.map { $0.vertical ? "Tall key" : "Wide key" } ?? control.title
        guard case .key(let number) = control, let layer else {
            members = []
            eligibility = nil
            canObserve = false
            switch control {
            case .dial:
                (name, detail) = (layer?.dial ?? "No saved assignments", "Saved encoder assignments")
                owner = .forBindings(layer?.encoderBindings.first ?? [])
            case .stick:
                (name, detail) = (layer?.stick ?? "No saved joystick mode", "Saved joystick mode")
                owner = layer?.stick == "Vendor" ? .integration : .forBindings(layer?.sectors.compactMap(\.binding) ?? [])
            case .sensor:
                (name, detail) = ("Cycle layers", "Tap the sensor to advance through the layer order saved in Input.")
                owner = layer == nil ? nil : .input
            case .key:
                (name, detail) = ("Assignment unavailable", "Waiting for layout")
                owner = nil
            }
            spokenAssignment = name
            if case .key = control { legends = [KeyLegend("?")] } else { legends = [] }
            return
        }
        let numbers = pair?.numbers ?? [number]
        let saved = numbers.compactMap { number -> (Int, PadBinding)? in
            guard layer.keys.indices.contains(number - 1) else { return nil }
            return (number, layer.keys[number - 1])
        }
        members = saved.map { Member(number: $0, binding: $1) }
        let savedEligibility = layer.rehearsalEligibility(for: number, cap: pair)
        eligibility = trackingPaused ? nil : savedEligibility
        canObserve = !trackingPaused && (pair.map { layer.canObserve($0) } ?? layer.canObserve(number))
        let bindings = saved.map { $0.1 }
        if VendorLegend.offersChatGPTHandoff(for: bindings) {
            owner = .chatGPT
        } else {
            owner = switch savedEligibility {
            case .eligible, .invalidKey: nil
            case .vendorIntegration, .deviceMacro, .noAPISignal, .sharedRoute: .forBindings(bindings)
            }
        }
        if pair != nil, let hint = VendorLegend(bindings) {
            name = hint.name
            detail = hint.detail
            spokenAssignment = hint.label
            legends = [KeyLegend(hint.title, hint.symbol)]
        } else {
            let names = members.map(\.name)
            let descriptions = members.map(\.detail)
            name = names.isEmpty ? "Unassigned" : Self.shared(names).joined(separator: " · ")
            spokenAssignment = names.isEmpty ? name :
                Self.shared(members.map { $0.hint?.label ?? $0.name }).joined(separator: " · ")
            let joined = Self.shared(descriptions).joined(separator: " + ")
            detail = pair != nil && canObserve ? "One press · \(joined)" : joined
            legends = members.isEmpty ? [KeyLegend("?")] : Self.shared(members.map(\.face))
        }
    }

    private static func shared<T: Equatable>(_ values: [T]) -> [T] {
        guard let first = values.first, values.allSatisfy({ $0 == first }) else { return values }
        return [first]
    }

    var help: String { "\(title) · \(name) · \(detail)" }

    func accessibilityValue(pressed: Bool) -> String {
        var value = spokenAssignment
        if trackingPaused { value += ", Last known layout" }
        if pressed { value += ", Pressed" }
        return value
    }

    func isPressed(in session: MonitorSession, at position: LayerPosition) -> Bool {
        !trackingPaused && members.contains { session.isDown(.init(position: position, number: $0.id)) }
    }

    var columns: CGFloat { pair?.vertical == false ? 2 : 1 }
    var rows: CGFloat { pair?.vertical == true ? 2 : 1 }
    private var centerOffset: CGPoint {
        let width = KeypadGeometry.columnCount
        let height = KeypadGeometry.rowCount
        return CGPoint(x: CGFloat(slot % width) + (columns - CGFloat(width)) / 2,
                       y: CGFloat(slot / width) + (rows - CGFloat(height)) / 2)
    }

    var turn: Double {
        atan2(centerOffset.y, centerOffset.x) / (2 * .pi)
    }

    func center(side: CGFloat, pitch: CGFloat) -> CGPoint {
        CGPoint(x: side * 0.50 + centerOffset.x * pitch, y: side * 0.49 + centerOffset.y * pitch)
    }

    func contains(_ control: Control) -> Bool {
        if case .key(let n) = control, let pair { return pair.contains(n) }
        return id == control
    }
}

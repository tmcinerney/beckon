import BeckonActions

/// Each control has one gesture. Instant operations run on a qualifying
/// release. A paired operation owns both edges and cannot be latched.
package enum BindingGesture: String, Codable, Sendable, CaseIterable {
    case tap, doubleTap, longPress, hold

    package static let holdMilliseconds = 500
    package static let doubleTapGap = 250

    init(_ trigger: ActionTrigger) { self = trigger == .hold ? .hold : .tap }

    package var trigger: ActionTrigger { self == .hold ? .hold : .tap }
}

/// Classify captured device times, independent of the main run loop.
/// A first tap never queues a delayed action. The next down either accepts
/// its release time or forgets it, even on an unassigned or busy key.
struct ReleaseGesture {
    enum Decision: Equatable {
        case run(PhysicalKey), busy, tooLong, requires(BindingGesture)
    }

    private struct Press {
        let key: PhysicalKey
        let down: Int
        let gesture: BindingGesture
        let second: Bool
    }

    private var current: Press?
    private var firstTap: (key: PhysicalKey, up: Int)?

    mutating func cancel() {
        current = nil
        firstTap = nil
    }

    mutating func receive(_ edge: ContactTransition, at time: Int, busy: Bool,
                          gesture: (PhysicalKey) -> BindingGesture?) -> Decision? {
        switch edge {
        case .overlap:
            cancel()
        case .down(let key):
            let previous = firstTap
            let alreadyDown = current != nil
            cancel()
            guard !alreadyDown, let gesture = gesture(key), gesture != .hold else { return nil }
            guard !busy else { return .busy }
            let second = previous.map {
                $0.key == key && Self.elapsed(from: $0.up, to: time).map { $0 < BindingGesture.doubleTapGap } == true
            } ?? false
            current = Press(key: key, down: time, gesture: gesture, second: second)
        case .up(let key):
            guard let press = current, key == press.key, let duration = Self.elapsed(from: press.down, to: time)
            else { cancel(); return nil }
            current = nil
            guard !busy else { return .busy }
            let long = duration >= BindingGesture.holdMilliseconds
            switch press.gesture {
            case .tap: return long ? .tooLong : .run(key)
            case .longPress: return long ? .run(key) : .requires(.longPress)
            case .doubleTap:
                if long { return .requires(.doubleTap) }
                if press.second { return .run(key) }
                firstTap = (key, time)
                return .requires(.doubleTap)
            case .hold: return nil
            }
        }
        return nil
    }

    private static func elapsed(from start: Int, to end: Int) -> Int? {
        let value = end.subtractingReportingOverflow(start)
        return !value.overflow && value.partialValue >= 0 ? value.partialValue : nil
    }
}

/// Classifies observed contacts for a local rehearsal. It has no output or device dependencies.
package struct PressRehearsal: Sendable {
    package enum State: Equatable, Sendable {
        case idle, pressed, waitingForSecondTap, held
    }

    private enum Phase: Sendable {
        case idle
        case pressed(until: Int, afterTap: Bool)
        case waiting(until: Int)
        case held
    }

    private struct Progress: Sendable {
        var phase: Phase = .idle
        var taps = 0
        var holds = 0

        // At the exact threshold the timer wins, regardless of delivery order.
        mutating func advance(to time: Int) {
            switch phase {
            case .pressed(let until, let afterTap) where time >= until:
                if afterTap { taps += 1 }
                holds += 1
                phase = .held
            case .waiting(let until) where time >= until:
                taps += 1
                phase = .idle
            default: break
            }
        }
    }

    package let holdMilliseconds: Int
    private let doubleTapMilliseconds: Int
    private var progress = Progress()
    private var lastEdge = Int.min
    private var timer = Int.min
    package private(set) var doubleTaps = 0
    package private(set) var cancelled = 0

    package init(holdMilliseconds: Int = 300, doubleTapMilliseconds: Int = BindingGesture.doubleTapGap) {
        self.holdMilliseconds = max(1, holdMilliseconds)
        self.doubleTapMilliseconds = max(1, doubleTapMilliseconds)
    }

    // A timer can run ahead of an already captured edge. Show its provisional
    // result, but always classify the next edge from the previous input time.
    private var displayed: Progress {
        var result = progress
        result.advance(to: timer)
        return result
    }

    package var holds: Int { displayed.holds }
    package var taps: Int { displayed.taps }

    package var state: State {
        switch displayed.phase {
        case .idle: return .idle
        case .pressed: return .pressed
        case .waiting: return .waitingForSecondTap
        case .held: return .held
        }
    }

    package var deadline: Int? {
        switch displayed.phase {
        case .pressed(let until, _), .waiting(let until): return until
        case .idle, .held: return nil
        }
    }

    package mutating func down(at milliseconds: Int) {
        guard acceptEdge(at: milliseconds) else { return }
        let until = Self.deadline(from: milliseconds, after: holdMilliseconds)
        switch progress.phase {
        case .idle: progress.phase = .pressed(until: until, afterTap: false)
        case .waiting: progress.phase = .pressed(until: until, afterTap: true)
        case .pressed, .held: break
        }
    }

    package mutating func up(at milliseconds: Int) {
        guard acceptEdge(at: milliseconds) else { return }
        switch progress.phase {
        case .pressed(_, true):
            doubleTaps += 1
            progress.phase = .idle
        case .pressed(_, false):
            progress.phase = .waiting(until: Self.deadline(from: milliseconds, after: doubleTapMilliseconds))
        case .held:
            progress.phase = .idle
        case .idle, .waiting:
            break
        }
    }

    private mutating func acceptEdge(at milliseconds: Int) -> Bool {
        guard milliseconds >= lastEdge else { return false }
        lastEdge = milliseconds
        progress.advance(to: milliseconds)
        return true
    }

    package mutating func advance(to milliseconds: Int) {
        timer = max(timer, milliseconds)
    }

    package mutating func cancel() {
        progress = displayed
        lastEdge = max(lastEdge, timer)
        guard state != .idle else { return }
        cancelled += 1
        progress.phase = .idle
    }

    package mutating func reset() {
        progress = Progress()
        lastEdge = .min
        timer = .min
        doubleTaps = 0
        cancelled = 0
    }

    private static func deadline(from milliseconds: Int, after interval: Int) -> Int {
        let (time, overflow) = milliseconds.addingReportingOverflow(interval)
        return overflow ? Int.max : time
    }
}

import CoreGraphics
import Dispatch

/// Prepare both edges before submitting either. The caller owns the delivery
/// scope (one PID or a reviewed global shortcut) and the lifetime of the press.
@MainActor
package struct KeyboardEventPair {
    private let downEvent: CGEvent
    private let upEvent: CGEvent

    package init?(code: CGKeyCode, modifiers: CGEventFlags, source: CGEventSourceStateID) {
        guard let events = CGEventSource(stateID: source),
              let down = CGEvent(keyboardEventSource: events, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: events, virtualKey: code, keyDown: false) else { return nil }
        down.flags = modifiers
        up.flags = modifiers
        downEvent = down
        upEvent = up
    }

    // The recording app distinguishes a tap from a hold using these
    // timestamps. Creation time would make every press look like a tap.
    package func down(at time: UInt64 = DispatchTime.now().uptimeNanoseconds) -> CGEvent {
        downEvent.timestamp = time
        return downEvent
    }

    package func up(at time: UInt64 = DispatchTime.now().uptimeNanoseconds) -> CGEvent {
        upEvent.timestamp = time
        return upEvent
    }

    package static func isBusy(_ code: CGKeyCode) -> Bool {
        let modifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]
        return CGEventSource.keyState(.combinedSessionState, key: code) ||
            !CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty
    }
}

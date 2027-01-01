import AppKit
import os
import XCTest

// Dependencies of the pinned VoiceInk sources. Replace the event tap,
// diagnostics, settings, and audio with in-memory implementations.
protocol ShortcutEventTap: AnyObject {
    var isValid: Bool { get }
    var isEnabled: Bool { get }
    func enable()
    func stop()
}

enum ShortcutEventTapError: Error { case runLoopSourceFailed, enableFailed }

final class InMemoryTap: ShortcutEventTap, Sendable {
    typealias Receiver = @Sendable (CGEventType, CGEvent) -> Bool
    private let input = OSAllocatedUnfairLock<Receiver?>(initialState: nil)
    var isValid: Bool { input.withLock { $0 != nil } }
    var isEnabled: Bool { isValid }
    func enable() {}
    func stop() { input.withLock { $0 = nil } }

    func install(_ mask: CGEventMask, _ receive: @escaping Receiver) -> InMemoryTap {
        for event in [CGEventType.keyDown, .keyUp] {
            XCTAssertNotEqual(mask & (1 << event.rawValue), 0)
        }
        input.withLock { $0 = receive }
        return self
    }

    func deliver(_ event: CGEvent) -> Bool {
        let receive = input.withLock { $0 }
        return receive?(event.type, event) == true
    }
}

// Never fall back to installing a tap on the host.
final class SystemShortcutEventTap: ShortcutEventTap {
    var isValid: Bool { false }
    var isEnabled: Bool { false }
    func enable() { XCTFail("No system event tap in the simulator") }
    func stop() {}
    init(eventsOfInterest: CGEventMask, handler: @escaping InMemoryTap.Receiver) throws {
        throw ShortcutEventTapError.enableFailed
    }
}

struct ShortcutEventTapThread: Sendable {
    static let shared = Self()
    var isCurrent: Bool { true }
    func performAndWait<T>(_ operation: () -> T) -> T { operation() }
}

enum UserSessionInputPolicy {
    static let allowsShortcutHandling = true
    static let allowsShortcutDispatch = true
    static func startObserving() {}
}

enum ShortcutDiagnostics {
    static func register(_ monitor: ShortcutMonitor, owner: String) {}
    static func notice(_ message: String) {}
    static func warning(_ message: String) {}
    static func error(_ message: String) {}
    static func observeEnvironment(reason: String) {}
    static func shouldTraceKey(code: UInt16, flags: NSEvent.ModifierFlags) -> Bool { false }
    static let captureSummary = "memory"
}

enum RecordingState { case idle, starting, recording }

@MainActor enum ShortcutStore {
    static var value: Shortcut?
    static func shortcut(for action: ShortcutAction) -> Shortcut? { value }
}

struct ModeStub { let id: UUID; let name: String }

struct ModeManager {
    static let shared = Self()
    func getConfiguration(with id: UUID) -> ModeStub? { nil }
}

enum StarterModeCatalog {
    static let templates: [ModeStub] = []
}

struct LegacyKeyboardShortcut {
    let carbonKeyCode: Int
    let carbonModifiers: Int
}

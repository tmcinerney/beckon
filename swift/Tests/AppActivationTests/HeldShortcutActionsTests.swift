import AppKit
import BeckonActions
import XCTest
@testable import AppActivation

@MainActor
final class HeldShortcutActionsTests: XCTestCase {
    private var permitted = true
    private var occupied = false
    private var secure = false
    private var events = [CGEvent]()
    private lazy var provider = HeldShortcutActions(keyboard: .init(
        canPost: { [unowned self] in permitted }, secure: { [unowned self] in secure },
        busy: { [unowned self] _ in occupied },
        prepare: { [unowned self] chord in
            try GlobalKeyboard.paired(chord) { [unowned self] in events.append($0) }
        }))

    private func choice() throws -> ActionChoice {
        try HeldShortcutActions.choice(keyCode: 2, modifiers: [.control, .option, .command])
    }

    private func review() async throws -> @MainActor () throws -> ActionRelease {
        let target = try choice()
        let catalog = try await ActionLibrary([provider]).discover(resolving: [target.id])
        guard case .hold(let down) = catalog.operations[target.id]?.operation else { throw CancellationError() }
        return down
    }

    func testActualEventsArePairedExactlyOnceEvenAfterPermissionLoss() async throws {
        let press = try await review()
        XCTAssertTrue(events.isEmpty)
        let up = try press()
        XCTAssertThrowsError(try press())
        permitted = false
        XCTAssertThrowsError(try up())
        try up()
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [2, 2])
        XCTAssertEqual(events.map(\.flags), Array(repeating: [.maskControl, .maskAlternate, .maskCommand], count: 2))
        XCTAssertThrowsError(try press())
        XCTAssertEqual(events.count, 2)
    }

    func testSecureFieldBusyKeyboardAndDeniedAccessNeverSubmit() async throws {
        let begin = try await review()
        secure = true
        XCTAssertThrowsError(try begin())
        secure = false
        occupied = true
        XCTAssertThrowsError(try begin())
        occupied = false
        permitted = false
        let target = try choice()
        let denied = try await ActionLibrary([provider]).discover(resolving: [target.id])
        XCTAssertNotNil(denied.groups.first?.options.first?.disabledReason)
        XCTAssertTrue(denied.operations.isEmpty)
        XCTAssertTrue(events.isEmpty)
    }

    func testManualChoiceMustBeCanonicalAndCannotIncludeAnotherAppOrMode() async throws {
        let target = try choice()
        let wrong = [[:], ["shortcut": "⌘Q"], ["shortcut": "⌘W"], ["shortcut": "D"],
                     ["shortcut": target.detail, "mode": "hybrid"], ["shortcut": "⌘N", "path": "/some.app"]]
        let refs = Set(wrong.map { ActionReference(action: target.id.action, parameters: $0) })
        let invalid = try await ActionLibrary([provider]).discover(resolving: refs)
        XCTAssertTrue(invalid.operations.isEmpty)
        XCTAssertEqual(provider.title(for: target.id), "Global · ⌃⌥⌘D")
        XCTAssertThrowsError(try HeldShortcutActions.choice(keyCode: 2, modifiers: []))
    }
}

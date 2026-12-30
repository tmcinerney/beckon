import CoreGraphics
import XCTest
@testable import AppActivation

@MainActor
final class KeyboardEventPairTests: XCTestCase {
    func testPreparedShortcutUsesMatchingKeyFlagsAndSeparateTimestampsWithoutPosting() throws {
        let pair = try XCTUnwrap(KeyboardEventPair(code: 18, modifiers: [.maskCommand], source: .privateState))
        let down = pair.down(at: 1_500_000_000)
        let up = pair.up(at: 2_650_000_000)
        XCTAssertEqual(down.type, .keyDown)
        XCTAssertEqual(up.type, .keyUp)
        XCTAssertEqual(up.timestamp - down.timestamp, 1_150_000_000)
        for event in [down, up] {
            XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), 18)
            XCTAssertEqual(event.flags, .maskCommand)
            XCTAssertEqual(event.getIntegerValueField(.keyboardEventAutorepeat), 0)
        }
    }
}

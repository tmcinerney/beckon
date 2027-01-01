import XCTest
@testable import CreatorMicroMonitor

final class HIDTimestampTests: XCTestCase {
    func testBufferedReportsUseArrivalForDurationAndHoldThreshold() throws {
        let key = PhysicalKey(position: Fixture.first, number: 1)
        for duration in [299, 300] {
            var timestamps = HIDTimestamp(startedAt: 900, numerator: 125, denominator: 3)
            var session = try Fixture.session()
            var rehearsal = PressRehearsal()
            // Both reports were queued until the same callback millisecond.
            let down = timestamps.milliseconds(1_000 * 24_000, receivedAt: 2_000)
            let up = timestamps.milliseconds(UInt64(1_000 + duration) * 24_000, receivedAt: 2_000)
            session.receive(Fixture.down, connection: 1, at: down)
            session.receive(Fixture.up, connection: 1, at: up)
            XCTAssertEqual(session.durations[key], duration)
            rehearsal.down(at: down)
            XCTAssertEqual(rehearsal.deadline, 1_300)
            rehearsal.advance(to: 2_000)
            rehearsal.up(at: up)
            rehearsal.advance(to: 2_000)
            XCTAssertEqual(rehearsal.holds, duration == 300 ? 1 : 0)
            XCTAssertEqual(rehearsal.taps, duration == 299 ? 1 : 0)
        }
    }

    func testNanosecondTimebaseTruncatesToUptimeMilliseconds() {
        var timestamps = HIDTimestamp(startedAt: 100, numerator: 1, denominator: 1)
        XCTAssertEqual(timestamps.milliseconds(112_999_999, receivedAt: 200), 112)
        XCTAssertEqual(timestamps.milliseconds(113_000_000, receivedAt: 200), 113)
    }

    func testMissingMismatchedOrRegressingTimestampsUseReceiptWithoutRewinding() {
        var timestamps = HIDTimestamp(startedAt: 100, numerator: 1, denominator: 1)
        XCTAssertEqual(timestamps.milliseconds(99_000_000, receivedAt: 110), 110)
        XCTAssertEqual(timestamps.milliseconds(0, receivedAt: 120), 120)
        XCTAssertEqual(timestamps.milliseconds(115_000_000, receivedAt: 130), 130)
        XCTAssertEqual(timestamps.milliseconds(141_000_000, receivedAt: 140), 140)
        XCTAssertEqual(timestamps.milliseconds(145_000_000, receivedAt: 150), 145)
        XCTAssertEqual(timestamps.milliseconds(145_000_000, receivedAt: 151), 145)
    }

    func testInvalidTimebaseAndOversizedTicksFallBackToReceipt() {
        for (numerator, denominator): (UInt32, UInt32) in [(0, 1), (1, 0), (.max, 1)] {
            var timestamps = HIDTimestamp(startedAt: 0, numerator: numerator, denominator: denominator)
            XCTAssertEqual(timestamps.milliseconds(.max, receivedAt: 100), 100)
        }
        var timestamps = HIDTimestamp(startedAt: 0, numerator: 1, denominator: 1)
        XCTAssertEqual(timestamps.milliseconds(0, receivedAt: 100), 100)
    }
}

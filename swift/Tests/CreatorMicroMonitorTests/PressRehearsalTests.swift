import XCTest
@testable import CreatorMicroMonitor

final class PressRehearsalTests: XCTestCase {
    func testShortPressWaitsUntilDoubleTapWindowCloses() {
        var rehearsal = PressRehearsal()
        rehearsal.down(at: 10)
        XCTAssertEqual(rehearsal.state, .pressed)
        XCTAssertEqual(rehearsal.deadline, 310)
        rehearsal.up(at: 309)
        XCTAssertEqual(rehearsal.state, .waitingForSecondTap)
        XCTAssertEqual(rehearsal.deadline, 559)
        rehearsal.advance(to: 558)
        XCTAssertEqual(rehearsal.taps, 0)
        rehearsal.advance(to: 559)
        XCTAssertEqual(rehearsal.taps, 1)
        XCTAssertEqual(rehearsal.doubleTaps, 0)
        XCTAssertEqual(rehearsal.holds, 0)
        XCTAssertEqual(rehearsal.state, .idle)
        XCTAssertNil(rehearsal.deadline)
    }

    func testSecondPressJustInsideWindowCanReleaseAfterOriginalDeadline() {
        var rehearsal = PressRehearsal(holdMilliseconds: 100, doubleTapMilliseconds: 75)
        rehearsal.down(at: 0)
        rehearsal.up(at: 20)
        rehearsal.down(at: 94)
        XCTAssertEqual(rehearsal.deadline, 194)
        rehearsal.advance(to: 95)
        XCTAssertEqual(rehearsal.taps, 0)
        rehearsal.up(at: 193)
        XCTAssertEqual(rehearsal.doubleTaps, 1)
        XCTAssertEqual(rehearsal.holds, 0)
        XCTAssertEqual(rehearsal.state, .idle)
        XCTAssertNil(rehearsal.deadline)
    }

    func testPressAtExactGapBeginsASeparateTapRegardlessOfTimerOrder() {
        for timerFirst in [false, true] {
            var rehearsal = PressRehearsal(holdMilliseconds: 100, doubleTapMilliseconds: 75)
            rehearsal.down(at: 0)
            rehearsal.up(at: 20)
            if timerFirst { rehearsal.advance(to: 95) }
            rehearsal.down(at: 95)
            if !timerFirst { rehearsal.advance(to: 95) }
            XCTAssertEqual(rehearsal.taps, 1)
            rehearsal.up(at: 105)
            rehearsal.advance(to: 180)
            XCTAssertEqual(rehearsal.taps, 2)
            XCTAssertEqual(rehearsal.doubleTaps, 0)
            XCTAssertEqual(rehearsal.holds, 0)
        }
    }

    func testReleaseAtExactHoldThresholdCountsOneHold() {
        for timerFirst in [false, true] {
            var rehearsal = PressRehearsal()
            rehearsal.down(at: 10)
            if timerFirst {
                rehearsal.advance(to: 310)
                XCTAssertEqual(rehearsal.state, .held)
            }
            rehearsal.up(at: 310)
            rehearsal.advance(to: 800)
            XCTAssertEqual(rehearsal.holds, 1)
            XCTAssertEqual(rehearsal.taps, 0)
            XCTAssertEqual(rehearsal.doubleTaps, 0)
            XCTAssertEqual(rehearsal.state, .idle)
            XCTAssertNil(rehearsal.deadline)
        }
    }

    func testMissedReleaseLeavesOneHoldUntilCancel() {
        var rehearsal = PressRehearsal()
        rehearsal.up(at: 0)
        rehearsal.down(at: 10)
        rehearsal.down(at: 299)
        XCTAssertEqual(rehearsal.deadline, 310)
        rehearsal.advance(to: 500)
        rehearsal.down(at: 600)
        rehearsal.advance(to: 900)
        XCTAssertEqual(rehearsal.holds, 1)
        XCTAssertEqual(rehearsal.state, .held)
        XCTAssertNil(rehearsal.deadline)
        rehearsal.cancel()
        rehearsal.up(at: 1_000)
        XCTAssertEqual(rehearsal.holds, 1)
        XCTAssertEqual(rehearsal.taps, 0)
        XCTAssertEqual(rehearsal.cancelled, 1)
        XCTAssertEqual(rehearsal.state, .idle)
    }

    func testCancellationDiscardsBothPendingTapsAndUnclassifiedPresses() {
        var rehearsal = PressRehearsal()
        rehearsal.down(at: 0)
        rehearsal.up(at: 20)
        rehearsal.cancel()
        rehearsal.cancel()
        rehearsal.advance(to: 300)
        XCTAssertEqual(rehearsal.cancelled, 1)
        XCTAssertEqual(rehearsal.taps, 0)
        XCTAssertNil(rehearsal.deadline)

        rehearsal.down(at: 310)
        rehearsal.up(at: 320)
        rehearsal.down(at: 330)
        rehearsal.cancel()
        rehearsal.up(at: 700)
        rehearsal.advance(to: 1_000)
        XCTAssertEqual(rehearsal.cancelled, 2)
        XCTAssertEqual(rehearsal.taps, 0)
        XCTAssertEqual(rehearsal.doubleTaps, 0)
        XCTAssertEqual(rehearsal.holds, 0)
        XCTAssertEqual(rehearsal.state, .idle)
    }

    func testTapThenHoldResolvesBothWithoutProducingADoubleTap() {
        var rehearsal = PressRehearsal(holdMilliseconds: 100, doubleTapMilliseconds: 75)
        rehearsal.down(at: 0)
        rehearsal.up(at: 10)
        rehearsal.up(at: 11)
        rehearsal.down(at: 20)
        rehearsal.advance(to: 119)
        XCTAssertEqual(rehearsal.taps, 0)
        XCTAssertEqual(rehearsal.holds, 0)
        rehearsal.advance(to: 120)
        XCTAssertEqual(rehearsal.taps, 1)
        XCTAssertEqual(rehearsal.holds, 1)
        XCTAssertEqual(rehearsal.state, .held)
        rehearsal.up(at: 140)
        XCTAssertEqual(rehearsal.doubleTaps, 0)
        XCTAssertEqual(rehearsal.state, .idle)
        XCTAssertNil(rehearsal.deadline)
    }

    func testRapidTripleCountsOneDoubleAndOneSingle() {
        var rehearsal = PressRehearsal()
        for start in [0, 20, 40] {
            rehearsal.down(at: start)
            rehearsal.up(at: start + 1)
        }
        XCTAssertEqual(rehearsal.doubleTaps, 1)
        XCTAssertEqual(rehearsal.taps, 0)
        XCTAssertEqual(rehearsal.deadline, 291)
        rehearsal.advance(to: 291)
        XCTAssertEqual(rehearsal.taps, 1)
        XCTAssertEqual(rehearsal.doubleTaps, 1)
        XCTAssertEqual(rehearsal.holds, 0)
    }

    func testDelayedSecondPressBeforeTapDeadlineCanStillMakeADouble() {
        var rehearsal = PressRehearsal()
        rehearsal.down(at: 0)
        rehearsal.up(at: 10)
        rehearsal.advance(to: 260)
        XCTAssertEqual(rehearsal.taps, 1)
        rehearsal.down(at: 259)
        rehearsal.up(at: 270)
        XCTAssertEqual(rehearsal.doubleTaps, 1)
        XCTAssertEqual(rehearsal.taps, 0)
        XCTAssertEqual(rehearsal.state, .idle)
    }

    func testDelayedSecondReleaseBeforeHoldDeadlineReplacesTheProvisionalHold() {
        var rehearsal = PressRehearsal()
        rehearsal.down(at: 0)
        rehearsal.up(at: 10)
        rehearsal.down(at: 20)
        rehearsal.advance(to: 320)
        XCTAssertEqual(rehearsal.holds, 1)
        XCTAssertEqual(rehearsal.taps, 1)
        rehearsal.up(at: 319)
        XCTAssertEqual(rehearsal.state, .idle)
        XCTAssertEqual(rehearsal.doubleTaps, 1)
        XCTAssertEqual(rehearsal.holds, 0)
        XCTAssertEqual(rehearsal.taps, 0)
    }

    func testOlderEventsCannotEndANewPressAndResetStartsClean() {
        var rehearsal = PressRehearsal()
        rehearsal.down(at: 0)
        rehearsal.advance(to: 300)
        rehearsal.cancel()
        rehearsal.down(at: 500)
        rehearsal.up(at: 499)
        XCTAssertEqual(rehearsal.state, .pressed)
        XCTAssertEqual(rehearsal.deadline, 800)
        rehearsal.reset()
        XCTAssertEqual(rehearsal.state, .idle)
        XCTAssertNil(rehearsal.deadline)
        XCTAssertEqual(rehearsal.holds, 0)
        XCTAssertEqual(rehearsal.cancelled, 0)
        rehearsal.down(at: 3)
        rehearsal.up(at: 4)
        rehearsal.advance(to: 254)
        XCTAssertEqual(rehearsal.taps, 1)
    }
}

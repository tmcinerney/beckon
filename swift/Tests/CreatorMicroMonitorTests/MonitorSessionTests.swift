import XCTest
@testable import CreatorMicroMonitor

final class MonitorSessionTests: XCTestCase {
    func testReportedSequenceCountsPairsIncludingSplitHold() throws {
        var s = try Fixture.session()
        for (down, up) in [(0, 54), (82, 1109)] {
            s.receive(Fixture.down, connection: 1, at: down)
            s.receive(Fixture.up, connection: 1, at: up)
        }
        XCTAssertEqual(s.completed, 2)
        XCTAssertEqual(s.history.compactMap(\.duration), [1027, 54])
        XCTAssertEqual(s.rawEdges, 4)
    }

    func testLateReleaseCannotEndNewHold() throws {
        var s = try Fixture.session()
        s.receive(Fixture.down, connection: 1, at: 0)
        s.disconnect(.waiting)
        XCTAssertEqual(s.cancelled, 1)
        XCTAssertNil(s.active)
        s.attach(2, transport: .bluetooth, cache: .success(try Fixture.layout()))
        XCTAssertEqual(s.transport, .bluetooth)
        s.receive(Fixture.down, connection: 2, at: 10)
        XCTAssertNil(s.lastKey)
        s.receive(Fixture.up, connection: 2, at: 15)
        s.receive(.layer(Fixture.first), connection: 2, at: 20)
        s.receive(Fixture.down, connection: 2, at: 30)
        s.receive(Fixture.up, connection: 1, at: 40)
        XCTAssertTrue(s.isDown(PhysicalKey(position: Fixture.first, number: 1)))
        XCTAssertEqual(s.completed, 0)
        s.receive(Fixture.up, connection: 2, at: 100)
        XCTAssertEqual(s.completed, 1)
        XCTAssertEqual(s.history.first?.duration, 70)
    }

    func testUnattributedDownBeforeStatusMustReleaseBeforeItCanCount() throws {
        var s = MonitorSession()
        s.attach(1, cache: .success(try Fixture.layout()))
        s.receive(Fixture.down, connection: 1, at: 0)
        s.receive(.layer(Fixture.first), connection: 1, at: 1)
        s.receive(Fixture.down, connection: 1, at: 2)
        s.receive(Fixture.up, connection: 1, at: 3)
        XCTAssertNil(s.lastKey)
        XCTAssertEqual(s.completed, 0)
        s.receive(Fixture.down, connection: 1, at: 4)
        s.receive(Fixture.up, connection: 1, at: 5)
        XCTAssertEqual(s.completed, 1)
    }

    func testRepeatedLayerIsHarmlessButSwitchCancels() throws {
        var s = try Fixture.session()
        s.receive(Fixture.down, connection: 1, at: 0)
        s.receive(.layer(Fixture.first), connection: 1, at: 4)
        XCTAssertEqual(s.cancelled, 0)
        s.receive(.layer(Fixture.second), connection: 1, at: 5)
        s.receive(Fixture.up, connection: 1, at: 9)
        XCTAssertEqual(s.cancelled, 1)
        XCTAssertEqual(s.completed, 0)
        s.receive(Fixture.down, connection: 1, at: 10)
        s.receive(Fixture.up, connection: 1, at: 200)
        XCTAssertEqual(s.lastKey?.number, 2)
        XCTAssertEqual(s.counts[PhysicalKey(position: Fixture.second, number: 2)], 1)
    }

    func testTransitionsOnlyIncludeLogicalEdgesForCurrentConnection() throws {
        var s = try Fixture.session()
        s.configureJoined([Fixture.first: [try XCTUnwrap(KeyPair(1, 2))]])
        let key = PhysicalKey(position: Fixture.first, number: 1)
        XCTAssertNil(s.receive(Fixture.down, connection: 9, at: 0))
        XCTAssertEqual(s.receive(.edge(route: "SA_2", down: true), connection: 1, at: 1), .down(key))
        XCTAssertNil(s.receive(Fixture.down, connection: 1, at: 2))
        XCTAssertNil(s.receive(.edge(route: "SA_2", down: false), connection: 1, at: 3))
        XCTAssertEqual(s.receive(Fixture.up, connection: 1, at: 4), .up(key))
        XCTAssertNil(s.receive(Fixture.up, connection: 1, at: 5))
    }

    func testRepeatedEdgesCannotDoubleCountOrExtend() throws {
        var s = try Fixture.session()
        for (time, event) in [Fixture.down, Fixture.down, Fixture.up, Fixture.up].enumerated() {
            s.receive(event, connection: 1, at: time)
        }
        XCTAssertEqual(s.completed, 1)
        XCTAssertEqual(s.rawEdges, 4)
        XCTAssertEqual(s.history.compactMap(\.duration), [2])
    }

    func testSharedActionIsUnattributed() throws {
        var s = try Fixture.session(shared: true)
        s.receive(Fixture.down, connection: 1, at: 0)
        s.receive(Fixture.up, connection: 1, at: 5)
        XCTAssertNil(s.lastKey)
        XCTAssertEqual(s.completed, 0)
        XCTAssertEqual(s.history.first?.kind, .ignored)
    }

    func testBoundedHistoryAndClearDuringHold() throws {
        var s = try Fixture.session()
        for i in 0..<40 {
            s.receive(Fixture.down, connection: 1, at: i)
            s.receive(Fixture.up, connection: 1, at: i + 1)
        }
        XCTAssertEqual(s.history.count, 32)
        XCTAssertEqual(s.completed, 40)
        s.receive(Fixture.down, connection: 1, at: 45)
        s.resetCounts()
        s.receive(Fixture.up, connection: 1, at: 55)
        XCTAssertEqual(s.completed, 0)
        XCTAssertTrue(s.counts.isEmpty)
    }

    func testStopOrMultiplePadsRejectFutureEvents() throws {
        for state: PadLink in [.multiple, .stopped, .unavailable] {
            var s = try Fixture.session()
            s.receive(Fixture.down, connection: 1, at: 0)
            s.disconnect(state)
            s.receive(Fixture.up, connection: 1, at: 5)
            XCTAssertEqual(s.completed, 0)
            XCTAssertEqual(s.cancelled, 1)
            XCTAssertNil(s.transport)
            XCTAssertNil(s.active)
        }
    }

    func testMissingLayerNeverCounts() {
        var session = MonitorSession()
        session.attach(1, cache: .failure(.missing))
        session.receive(.edge(route: "SA_1", down: true), connection: 1, at: 0)
        session.receive(.edge(route: "SA_1", down: false), connection: 1, at: 5)
        XCTAssertNil(session.active)
        XCTAssertEqual(session.rawEdges, 2)
        XCTAssertEqual(session.completed, 0)
    }
}

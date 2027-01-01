import XCTest
@testable import CreatorMicroMonitor

final class PhysicalPressTests: XCTestCase {
    private let first = PhysicalKey(position: Fixture.first, number: 1)
    private let second = PhysicalKey(position: Fixture.first, number: 2)

    func testExternalCapChangeCancelsHoldsAndRequiresFreshDownAfterReload() throws {
        var s = try Fixture.session()
        XCTAssertEqual(s.receive(Fixture.down, connection: 1, at: 10), .down(first))
        s.suspendCapAttribution()
        XCTAssertNil(s.lastKey)
        XCTAssertFalse(s.isDown(first))
        XCTAssertFalse(s.canSelectLayer)
        XCTAssertEqual(s.cancelled, 1)
        XCTAssertNil(s.receive(Fixture.up, connection: 1, at: 12))
        XCTAssertNil(s.receive(Fixture.down, connection: 1, at: 15))
        s.configureCaps(PadPreferences())
        XCTAssertNil(s.receive(Fixture.down, connection: 1, at: 16))
        XCTAssertNil(s.receive(Fixture.up, connection: 1, at: 17))
        XCTAssertEqual(s.completed, 0)
        XCTAssertEqual(s.pressSequence, 1)
        XCTAssertEqual(s.receive(Fixture.down, connection: 1, at: 22), .down(first))
        XCTAssertEqual(s.receive(Fixture.up, connection: 1, at: 29), .up(first))
        XCTAssertEqual(s.counts[first], 1)
        XCTAssertEqual(s.rawEdges, 7)
    }

    func testOnlyANewAttributedDownMovesTheLiveInspector() throws {
        var s = try Fixture.session()
        let before = s.pressSequence
        XCTAssertEqual(s.receive(Fixture.down, connection: 1, at: 0), .down(first))
        XCTAssertEqual(s.pressSequence, before + 1)
        XCTAssertTrue(s.isDown(first))
        XCTAssertNil(s.receive(Fixture.down, connection: 1, at: 1))
        XCTAssertEqual(s.receive(Fixture.up, connection: 1, at: 2), .up(first))
        XCTAssertNil(s.receive(.edge(route: "SA_3", down: true), connection: 1, at: 3))
        XCTAssertNil(s.receive(.edge(route: "SA_3", down: false), connection: 1, at: 4))
        XCTAssertEqual(s.rawEdges, 5)
        XCTAssertEqual(s.lastKey, first)
        XCTAssertEqual(s.pressSequence, before + 1, "An unmatched edge must not reselect the previous key")
        XCTAssertEqual(s.receive(Fixture.down, connection: 1, at: 5), .down(first))
        XCTAssertEqual(s.pressSequence, before + 2)
    }

    func testShortBounceGraceCannotExtendPastOriginalDown() throws {
        var s = try Fixture.session()
        XCTAssertEqual(s.receive(Fixture.down, connection: 1, at: 101), .down(first))
        XCTAssertNil(s.receive(Fixture.down, connection: 1, at: 120))
        XCTAssertEqual(s.receive(Fixture.down, connection: 1, at: 121), .overlap)
        XCTAssertEqual(s.receive(Fixture.up, connection: 1, at: 140), .up(first))
        XCTAssertEqual(s.completed, 1)
        XCTAssertEqual(s.history.first?.duration, 39)
    }

    func testBackToBackWirePulsesCompleteEvenWithinOneMillisecond() throws {
        var s = try Fixture.session()
        var wire = WireDecoder()
        let pulse = #"{"m":"kb.sa","p":{"sa":1,"act":1}}{"m":"kb.sa","p":{"sa":1,"act":0}}"#
        var bytes = Array((pulse + pulse).utf8)[...]
        var transitions: [ContactTransition] = []
        while !bytes.isEmpty {
            let chunk = bytes.prefix(Report.maxPayload)
            let report = [Report.id, Report.Channel.rpc.rawValue, UInt8(chunk.count)] + chunk
            for event in wire.receive(Array(report), reportID: UInt32(Report.id)) {
                if let edge = s.receive(event, connection: 1, at: 10) { transitions.append(edge) }
            }
            bytes = bytes.dropFirst(chunk.count)
        }
        XCTAssertEqual(transitions, [.down(first), .up(first), .down(first), .up(first)])
        XCTAssertFalse(s.isDown(first))
        XCTAssertEqual(s.durations[first], 0)
        XCTAssertEqual(s.counts[first], 2)
        XCTAssertEqual(s.completed, 2)
        XCTAssertEqual(s.pressSequence, 2)
    }

    func testNoInspectorTargetForSharedNonGridMacroOrMissingAPISignals() throws {
        let keymap = Data("""
            {"profiles":[{"layers":[{"name":"No unique key","layout":{
                "keymap":[["SA_1","SA_1"],["SA_2","KA_A3","SA_3","SA_4"],
                    ["A","B","C","D"],["A","B","C"]],
                "encoders":[["SA_2","A","B"]]
            }}]}]}
            """.utf8)
        let layout = try InputLayout(keymap: keymap, actions: Fixture.actions)
        var s = MonitorSession()
        s.attach(1, cache: .success(layout))
        s.receive(.layer(Fixture.first), connection: 1, at: 0)
        for route in ["SA_1", "SA_2", "KA_A3", "SA_3", "SA_4", "KV_OAI_AG02"] {
            for down in [true, false] {
                XCTAssertNil(s.receive(.edge(route: route, down: down), connection: 1, at: 1))
                XCTAssertEqual(s.history.first?.kind, .ignored)
                XCTAssertNil(s.history.first?.key)
            }
        }
        XCTAssertEqual(s.rawEdges, 12)
        XCTAssertEqual(s.pressSequence, 0)
        XCTAssertNil(s.lastKey)
        XCTAssertTrue(s.counts.isEmpty)
        XCTAssertEqual(s.completed, 0)
    }

    func testReloadedCapCancelsTheOldPressUntilBothContactsRelease() throws {
        var s = try Fixture.session()
        var preferences = PadPreferences()
        preferences.setWide(try XCTUnwrap(KeyPair(1, 2)), enabled: true)
        s.configureCaps(preferences)
        let otherDown = PadEvent.edge(route: "SA_2", down: true)
        let otherUp = PadEvent.edge(route: "SA_2", down: false)
        XCTAssertEqual(s.receive(otherDown, connection: 1, at: 0), .down(first))
        XCTAssertNil(s.receive(Fixture.down, connection: 1, at: 1))
        s.configureCaps(preferences)
        XCTAssertTrue(s.isDown(first))
        XCTAssertTrue(s.isDown(second))
        XCTAssertEqual(s.pressSequence, 1)
        s.configureCaps(PadPreferences())
        XCTAssertFalse(s.isDown(first))
        XCTAssertFalse(s.isDown(second))
        XCTAssertNil(s.lastKey)
        XCTAssertEqual(s.cancelled, 1)
        XCTAssertNil(s.receive(otherUp, connection: 1, at: 2))
        XCTAssertNil(s.receive(otherDown, connection: 1, at: 3))
        XCTAssertNil(s.receive(Fixture.up, connection: 1, at: 4))
        XCTAssertNil(s.receive(otherUp, connection: 1, at: 5))
        XCTAssertEqual(s.completed, 0)
        XCTAssertEqual(s.pressSequence, 1)
        XCTAssertEqual(s.receive(otherDown, connection: 1, at: 6), .down(second))
        XCTAssertFalse(s.isDown(first))
        XCTAssertTrue(s.isDown(second))
        XCTAssertEqual(s.receive(otherUp, connection: 1, at: 7), .up(second))
        XCTAssertEqual(s.counts, [second: 1])
    }

    func testReconnectResetsPerKeyMeasurementsAndClearResetsAllActivity() throws {
        var s = try Fixture.session()
        s.receive(Fixture.down, connection: 1, at: 0)
        s.receive(Fixture.up, connection: 1, at: 10)
        s.receive(Fixture.down, connection: 1, at: 20)
        s.attach(2, cache: .success(try Fixture.layout()))
        XCTAssertFalse(s.isDown(first))
        XCTAssertNil(s.lastKey)
        XCTAssertEqual(s.cancelled, 1)
        XCTAssertEqual(s.completed, 1)
        XCTAssertTrue(s.durations.isEmpty)
        XCTAssertTrue(s.counts.isEmpty)
        XCTAssertNil(s.receive(Fixture.up, connection: 1, at: 30))
        s.receive(.layer(Fixture.first), connection: 2, at: 35)
        s.receive(Fixture.down, connection: 2, at: 40)
        XCTAssertEqual(s.pressSequence, 3)
        s.resetCounts()
        XCTAssertEqual(s.pressSequence, 3)
        XCTAssertEqual(s.completed, 0)
        XCTAssertEqual(s.cancelled, 0)
        XCTAssertEqual(s.rawEdges, 0)
        XCTAssertTrue(s.history.isEmpty)
        XCTAssertNil(s.lastKey)
        XCTAssertFalse(s.isDown(first))
        XCTAssertNil(s.receive(Fixture.up, connection: 2, at: 50))
        XCTAssertEqual(s.completed, 0)
        XCTAssertEqual(s.receive(Fixture.down, connection: 2, at: 60), .down(first))
        XCTAssertEqual(s.pressSequence, 4)
    }
}

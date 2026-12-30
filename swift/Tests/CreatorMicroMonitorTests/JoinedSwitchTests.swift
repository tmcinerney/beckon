import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class JoinedSwitchTests: XCTestCase {
    func testPairRequiresGridNeighbors() {
        let neighbors = [
            1: [2, 4], 2: [5], 3: [4, 7], 4: [5, 8], 5: [6, 9],
            6: [10], 7: [8], 8: [9, 11], 9: [10, 12], 10: [13],
            11: [12], 12: [13],
        ]
        for first in 0...14 {
            for second in first...14 {
                let pair = KeyPair(first, second)
                XCTAssertEqual(pair != nil, neighbors[first]?.contains(second) == true, "\(first), \(second)")
                XCTAssertEqual(pair, KeyPair(second, first))
                if let pair {
                    XCTAssertEqual(pair.first, first)
                    XCTAssertEqual(pair.second, second)
                    XCTAssertTrue(pair.contains(first))
                    XCTAssertTrue(pair.contains(second))
                    XCTAssertFalse(pair.contains(0))
                }
            }
        }
    }

    func testContactRollUsesFirstDownAndFinalRelease() throws {
        var session = try self.session()
        let first = key(1)
        let second = key(2)
        XCTAssertEqual(session.canonical(second), first)
        edge("SA_2", true, at: 10, in: &session)
        XCTAssertEqual(session.lastKey, first)
        XCTAssertTrue(session.isDown(first))
        XCTAssertTrue(session.isDown(second))

        edge("SA_2", true, at: 11, in: &session)
        edge("SA_1", true, at: 20, in: &session)
        edge("SA_2", false, at: 30, in: &session)
        edge("SA_2", false, at: 35, in: &session)
        edge("SA_2", true, at: 40, in: &session)
        edge("SA_1", false, at: 50, in: &session)
        XCTAssertEqual(session.completed, 0)
        XCTAssertTrue(session.isDown(first))

        edge("SA_2", false, at: 90, in: &session)
        XCTAssertEqual(session.rawEdges, 8)
        XCTAssertEqual(session.completed, 1)
        XCTAssertEqual(session.counts, [first: 1])
        XCTAssertFalse(session.isDown(first))
        XCTAssertFalse(session.isDown(second))
        let folded = session.history.reversed().filter { [.down, .up].contains($0.kind) }
        XCTAssertEqual(folded.map(\.kind), [.down, .up])
        XCTAssertEqual(folded.compactMap(\.key), [1, 1])
        XCTAssertEqual(folded.compactMap(\.duration), [80])
    }

    func testContactGapStartsANewHold() throws {
        var session = try self.session()
        edge("SA_1", true, at: 10, in: &session)
        edge("SA_1", false, at: 11, in: &session)
        edge("SA_2", true, at: 13, in: &session)
        edge("SA_2", false, at: 21, in: &session)
        XCTAssertEqual(session.counts, [key(1): 2])
        XCTAssertEqual(session.history.compactMap(\.duration), [8, 1])
        XCTAssertEqual(session.rawEdges, 4)
    }

    func testSameBindingsStayIndependentWithoutExplicitPair() throws {
        var session = try self.session(configured: false)
        XCTAssertEqual(session.canonical(key(2)), key(2))
        edge("SA_2", true, at: 10, in: &session)
        edge("SA_1", true, at: 21, in: &session)
        edge("SA_2", false, at: 40, in: &session)
        XCTAssertFalse(session.isDown(key(2)))
        XCTAssertTrue(session.isDown(key(1)))
        edge("SA_1", false, at: 50, in: &session)
        XCTAssertEqual(session.counts, [key(1): 1, key(2): 1])
        XCTAssertEqual(session.history.compactMap(\.duration), [29, 30])
    }

    func testRequiresDistinctRoutesWithNoOtherMatchingKey() throws {
        for bindings in [
            ["SA_1", "SA_1", "KC_NONE"],
            ["SA_1", "SA_2", "SA_2"],
            ["SA_1", "KC_NONE", "KC_NONE"],
        ] {
            var session = try self.session(layout: layout([bindings]))
            XCTAssertEqual(session.canonical(key(2)), key(2), "\(bindings)")
            let route = bindings[1]
            edge(route, true, at: 1, in: &session)
            edge(route, false, at: 2, in: &session)
            XCTAssertEqual(session.completed, 0)
            XCTAssertEqual(session.history.first?.kind, .ignored)
        }
    }

    func testRejectsBothOverlappingGroupsAndKeepsDisjointGroup() throws {
        let layout = try layout([["SA_1", "SA_2", "KV_OAI_A", "KV_OAI_B", "KV_OAI_C", "KC_NONE", "KV_OAI_D"]])
        var session = try self.session(layout: layout, configured: false)
        let top = try XCTUnwrap(KeyPair(1, 2))
        let vertical = try XCTUnwrap(KeyPair(1, 4))
        let disjoint = try XCTUnwrap(KeyPair(3, 7))
        session.configureJoined([Fixture.first: [top, vertical, disjoint]])
        XCTAssertEqual(session.canonical(key(2)), key(2))
        XCTAssertEqual(session.canonical(key(4)), key(4))
        XCTAssertEqual(session.canonical(key(7)), key(3))
    }

    func testLayerChangesCancelOnceAndDoNotMatchOldReleases() throws {
        let layout = try layout([["SA_1", "SA_2"], ["SA_2", "SA_1"]])
        var session = try self.session(layout: layout)
        edge("SA_1", true, at: 1, in: &session)
        edge("SA_2", true, at: 2, in: &session)
        session.receive(.layer(Fixture.first), connection: 1, at: 3)
        XCTAssertEqual(session.cancelled, 0)
        session.receive(.layer(Fixture.second), connection: 1, at: 4)
        XCTAssertEqual(session.cancelled, 1)
        XCTAssertEqual(session.history.filter { $0.kind == .cancelled }.compactMap(\.key), [1])
        XCTAssertNil(session.lastKey)
        XCTAssertFalse(session.isDown(key(1)))
        let independent = key(2, on: Fixture.second)
        XCTAssertEqual(session.canonical(independent), independent)
        edge("SA_1", true, at: 5, in: &session)
        edge("SA_1", false, at: 6, in: &session)
        edge("SA_2", false, at: 7, in: &session)
        XCTAssertEqual(session.completed, 0)
        edge("SA_1", true, at: 8, in: &session)
        edge("SA_1", false, at: 10, in: &session)
        XCTAssertEqual(session.counts, [independent: 1])
    }

    func testResetDropsJoinAndWaitsForHeldContactsToRelease() throws {
        var session = try self.session()
        edge("SA_1", true, at: 1, in: &session)
        edge("SA_2", true, at: 2, in: &session)
        session.resetCounts()
        XCTAssertFalse(session.isDown(key(1)))
        XCTAssertTrue(session.history.isEmpty)
        edge("SA_1", false, at: 3, in: &session)
        edge("SA_1", true, at: 4, in: &session)
        edge("SA_2", false, at: 5, in: &session)
        edge("SA_1", false, at: 6, in: &session)
        XCTAssertEqual(session.completed, 0)
        XCTAssertEqual(session.cancelled, 0)
        XCTAssertEqual(session.rawEdges, 4)
        edge("SA_2", true, at: 7, in: &session)
        edge("SA_2", false, at: 10, in: &session)
        XCTAssertEqual(session.counts, [key(1): 1])
    }

    func testReconfiguringDuringHoldPreservesUnrelatedKeys() throws {
        let layout = try layout([["SA_1", "SA_2", "KV_OAI_A"]])
        var session = try self.session(layout: layout, configured: false)
        edge("SA_1", true, at: 1, in: &session)
        edge("SA_1", false, at: 2, in: &session)
        edge("SA_2", true, at: 3, in: &session)
        edge("KV_OAI_A", true, at: 4, in: &session)
        let pair = try XCTUnwrap(KeyPair(2, 1))
        session.configureJoined([Fixture.first: [pair]])
        XCTAssertTrue(session.counts.isEmpty)
        XCTAssertTrue(session.isDown(key(3)))
        XCTAssertFalse(session.isDown(key(2)))
        XCTAssertEqual(session.cancelled, 1)
        edge("SA_1", true, at: 5, in: &session)
        edge("SA_2", false, at: 6, in: &session)
        XCTAssertFalse(session.isDown(key(1)))
        edge("SA_1", false, at: 7, in: &session)
        edge("SA_1", true, at: 8, in: &session)
        session.configureJoined([Fixture.first: [pair]])
        XCTAssertTrue(session.isDown(key(1)))
        XCTAssertEqual(session.cancelled, 1)
        edge("SA_1", false, at: 10, in: &session)
        edge("KV_OAI_A", false, at: 12, in: &session)
        XCTAssertEqual(session.counts, [key(1): 1, key(3): 1])
        XCTAssertEqual(session.history.compactMap(\.duration), [8, 2, 1])
    }

    func testDisconnectClearsContactsAndRevalidatesAgainstNextPad() throws {
        for state: PadLink in [.stopped, .waiting] {
            var session = try self.session()
            edge("SA_1", true, at: 1, in: &session)
            edge("SA_2", true, at: 2, in: &session)
            session.disconnect(state)
            XCTAssertEqual(session.cancelled, 1)
            XCTAssertFalse(session.isDown(key(1)))
            session.attach(2, cache: .success(try layout([["SA_1", "KC_NONE"]])))
            session.receive(.layer(Fixture.first), connection: 2, at: 3)
            XCTAssertEqual(session.canonical(key(2)), key(2))
            edge("SA_1", true, at: 5, token: 2, in: &session)
            edge("SA_1", false, at: 6, in: &session)
            XCTAssertTrue(session.isDown(key(1)))
            edge("SA_1", false, at: 12, token: 2, in: &session)
            XCTAssertEqual(session.cancelled, 1)
            XCTAssertEqual(session.counts, [key(1): 1])
            XCTAssertEqual(session.history.first?.duration, 7)
            XCTAssertEqual(session.rawEdges, 4)
        }
    }

    private func key(_ number: Int, on position: LayerPosition = Fixture.first) -> PhysicalKey {
        PhysicalKey(position: position, number: number)
    }

    private func edge(_ route: String, _ down: Bool, at time: Int, token: UInt64 = 1,
                      in session: inout MonitorSession) {
        session.receive(.edge(route: route, down: down), connection: token, at: time)
    }

    private func session(layout saved: InputLayout? = nil, configured: Bool = true) throws -> MonitorSession {
        var session = MonitorSession()
        if configured { session.configureJoined([Fixture.first: [try XCTUnwrap(KeyPair(1, 2))]]) }
        session.attach(1, cache: .success(try saved ?? layout([["SA_1", "SA_2"]])))
        session.receive(.layer(Fixture.first), connection: 1, at: 0)
        return session
    }

    private func layout(_ bindings: [[String]]) throws -> InputLayout {
        let layers: [[String: Any]] = bindings.map { codes in
            let keys = codes + Array(repeating: "KC_NONE", count: 13 - codes.count)
            let rows = [0..<2, 2..<6, 6..<10, 10..<13].map { Array(keys[$0]) }
            return ["name": "Fixture", "layout": ["keymap": rows]]
        }
        let keymap = try JSONSerialization.data(withJSONObject: ["profiles": [["layers": layers]]])
        let actions = Data("""
            {"smartActions":{
                "SA_1":{"type":"API","name":"Same label","payload":{"id":"fixture.same"}},
                "SA_2":{"type":"API","name":"Same label","payload":{"id":"fixture.same"}}
            }}
            """.utf8)
        return try InputLayout(keymap: keymap, actions: actions)
    }
}

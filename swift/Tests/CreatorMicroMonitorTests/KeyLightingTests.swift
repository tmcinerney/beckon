import BeckonActions
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class KeyLightingTests: XCTestCase {
    let red = KeyLightingAppearance.solid(color: 0xff0000, brightness: 0.8)

    func testAnimatedEffectsAreSingleDeviceCommandsWithAnExplicitSpeed() throws {
        for (effect, code) in [(BindingLight.Effect.breathe, 4), (.pulse, 6), (.rainbow, 3)] {
            let setup = try Setup(dim: true, bindHoldMic: true)
            let f = setup.device
            f.receive(#"{"m":"kb.sa","p":{"sa":24,"act":1}}"#)
            let light = BindingLight(color: 0x123456, effect: effect, brightness: 0.67, speed: 0.73)
            f.session.setKeyLighting(setup.request(.effect(light)))
            try resume(f)
            f.session.setKeyLighting(setup.request(.effect(light)))
            let requests = try messages(f)
            XCTAssertEqual(requests.count, 1)
            let first = params(try XCTUnwrap(requests.first))
            XCTAssertEqual(first["sa"] as? [Int], [23, 24])
            XCTAssertEqual(first["e"] as? Int, code)
            XCTAssertEqual(first["s"] as? Double, 0.73)
            XCTAssertEqual(first["c"] as? Int, 0x123456)
            XCTAssertEqual(first["b"] as? Double, 0.25)
            f.receive(#"{"m":"kb.sa","p":{"sa":24,"act":0}}"#)
            f.session.setKeyLighting(setup.request(.clear))
            let restored = try messages(f)
            XCTAssertEqual(restored.count, 2)
            let last = params(try XCTUnwrap(restored.last))
            XCTAssertEqual(Set(last.keys), ["sa", "e"])
            XCTAssertEqual(last["e"] as? Int, 0)
        }
        for invalid in [BindingLight(color: 1, effect: .off), .init(color: 1, speed: .nan),
                        .init(color: 1, speed: 1.1), .init(color: 0x1000000), .init(color: 1, brightness: -0.1)] {
            XCTAssertNil(KeyLightingWire.reports(ids: [1], appearance: .effect(invalid), requestID: 1))
        }
    }

    func testGroupedWireBytesAndRestorationContainOnlyTheRequestedActionIDs() {
        let id = LayerRequestIDs.maximum
        let firstPaint = "\r\n" + #"{"id":2147483647,"method":"kb.sa.rgb","params":{"b":0.25,"c"#
        let secondPaint = #"":16711680,"e":1,"sa":[23,24]}}"# + "\r\n"
        let paint: [[UInt8]] = [
            [6, 2, 61] + firstPaint.utf8,
            [6, 2, 33] + secondPaint.utf8 + Array(repeating: 0, count: 28),
        ]
        let firstClear = "\r\n" + #"{"id":2147483647,"method":"kb.sa.rgb","params":{"e":0,"sa":"#
        let secondClear = "[23,24]}}\r\n"
        let clear: [[UInt8]] = [
            [6, 2, 61] + firstClear.utf8,
            [6, 2, 11] + secondClear.utf8 + Array(repeating: 0, count: 50),
        ]
        XCTAssertEqual(KeyLightingWire.reports(ids: [23, 24], appearance: .solid(color: 0xff0000, brightness: 0.25),
                                              requestID: id), paint)
        XCTAssertEqual(KeyLightingWire.reports(ids: [23, 24], appearance: .clear, requestID: id), clear)
        for ids in [[], [0], [23, 23], [0x0100_0000]] {
            XCTAssertNil(KeyLightingWire.reports(ids: ids, appearance: .clear, requestID: id))
        }
        XCTAssertNil(KeyLightingWire.reports(ids: [23], appearance: .solid(color: 0xff0000, brightness: .nan),
                                            requestID: id))
    }

    func testGroupedPressDimsAndReleaseRestoresWithCorrelatedStatus() throws {
        let setup = try Setup(dim: true)
        let f = setup.device
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        let sent = try messages(f)
        let paint = try XCTUnwrap(sent.last)
        XCTAssertEqual(paint["method"] as? String, "kb.sa.rgb")
        XCTAssertEqual(params(paint)["sa"] as? [Int], [23, 24])
        XCTAssertEqual(params(paint)["c"] as? Int, 0xff0000)
        XCTAssertEqual(params(paint)["b"] as? Double, 0.25)
        XCTAssertEqual(params(paint)["e"] as? Int, 1)
        guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == .sent else { return XCTFail("Missing sent status") }
        let id = try XCTUnwrap(paint["id"] as? Int)
        f.receive(#"{"id":\#(id),"method":"lights.preview","result":{"ok":1}}"#)
        guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == .sent else { return XCTFail("Wrong method matched") }
        f.receive(#"{"id":\#(id),"result":{"ok":1}}"#)
        guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == .accepted else { return XCTFail("Missing reply") }

        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
        f.session.setKeyLighting(setup.request(.clear))
        XCTAssertEqual(try messages(f).count, 1, "Wait for the device queue cooldown")
        try resume(f)
        let restored = try messages(f)
        XCTAssertEqual(restored.count, 2)
        let release = params(try XCTUnwrap(restored.last))
        XCTAssertEqual(Set(release.keys), ["e", "sa"])
        XCTAssertEqual(release["sa"] as? [Int], [23, 24])
        XCTAssertEqual(release["e"] as? Int, 0)
    }

    func testRapidReleaseCoalescesUnsentPaint() throws {
        let setup = try Setup()
        let f = setup.device
        f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red, keys: [1]))
        f.receive(#"{"m":"kb.sa","p":{"sa":24,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        f.receive(#"{"m":"kb.sa","p":{"sa":24,"act":0}}"#)
        f.session.setKeyLighting(setup.request(.clear))
        try resume(f)
        XCTAssertEqual(try messages(f).map { params($0)["sa"] as? [Int] }, [[1]])
    }

    func testLayerSwitchClearsOldGroupWithSharedIDsAndCloseDrainsCurrentGroup() throws {
        let setup = try Setup()
        let f = setup.device
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
        let release = params(try XCTUnwrap(try messages(f).last))
        XCTAssertEqual(release["sa"] as? [Int], [23, 24])
        XCTAssertEqual(release["e"] as? Int, 0)
        try resume(f)
        f.receive(#"{"m":"kb.sa","p":{"sa":24,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red, position: Fixture.second))
        f.lifetime.retire()
        var closed = false
        f.session.close { closed = true }
        XCTAssertFalse(closed)
        XCTAssertEqual(try messages(f).map { params($0)["e"] as? Int }, [1, 0, 1, 0])
        f.driver.closeCompletion?()
        XCTAssertTrue(closed)
    }

    func testNoPaintWithoutExactOptInLayoutConnectionAndOwner() throws {
        for scenario in ["off", "idle", "token", "revision", "review", "cache", "owner", "preferences", "cancelled", "multiple"] {
            let setup = try Setup(mode: scenario == "off" ? .off : .presses, reviewed: scenario != "review")
            let f = setup.device
            if scenario != "idle" { f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#) }
            let intent = LayerIntent()
            switch scenario {
            case "cache":
                try Fixture.keymap().write(to: f.cache.appendingPathComponent("keymap.json"), options: .atomic)
            case "owner": f.otherController = true
            case "preferences": _ = try setup.store.save(.initial, replacing: setup.snapshot)
            case "cancelled": intent.cancel()
            case "multiple": f.attach(2)
            default: break
            }
            let request = setup.request(red, connection: scenario == "token" ? 99 : 1,
                                        layoutRevision: scenario == "revision" ? "other" : nil, intent: intent)
            f.session.setKeyLighting(request)
            XCTAssertTrue(try messages(f).isEmpty, scenario)
        }
    }

    func testAgentModeRequiresASavedBindingAndAnUnambiguousAPIGroup() throws {
        let setup = try Setup(mode: .agents, bindMic: true)
        let f = setup.device
        f.session.setKeyLighting(setup.request(red, keys: [1]))
        XCTAssertTrue(try messages(f).isEmpty)
        f.session.setKeyLighting(setup.request(red))
        XCTAssertEqual(try messages(f).map { params($0)["sa"] as? [Int] }, [[23, 24]])

        let shared = try XCTUnwrap(try Fixture.layout(shared: true)[Fixture.first])
        XCTAssertNil(KeyLightingGroup(keys: [1, 2], in: shared))
        let vendor = try XCTUnwrap(try Fixture.layout()[Fixture.second])
        XCTAssertNil(KeyLightingGroup(keys: [3], in: vendor))
    }

    func testStopDoesNotRestoreAcrossAnOwnerOrCacheChange() throws {
        for owner in [true, false] {
            let setup = try Setup()
            let f = setup.device
            f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
            f.session.setKeyLighting(setup.request(red))
            let count = f.driver.writes.count
            f.otherController = owner
            if !owner {
                try Fixture.keymap().write(to: f.cache.appendingPathComponent("keymap.json"), options: .atomic)
            }
            f.session.close {}
            XCTAssertEqual(f.driver.writes.count, count)
        }
    }

    func testLayerPreviewAndSplitKeyLightingRepliesRemainIndependent() {
        let preview = LayerRequest(lightingID: 37)
        let lighting = LayerRequest(lightingID: 38, method: .keys)
        let text = #"{"id":38,"method":"kb.sa.rgb","result":{"ok":1}}"#
        var wire = WireDecoder()
        let bytes = Array(text.utf8)
        let first = Array(bytes.prefix(20))
        let last = Array(bytes.dropFirst(20))
        XCTAssertTrue(wire.receive([6, 2, 20] + first, reportID: 6, pending: preview, keyLighting: [lighting]).isEmpty)
        XCTAssertEqual(wire.receive([6, 2, UInt8(last.count)] + last, reportID: 6, pending: nil, keyLighting: [lighting]),
                       [.reply(.acknowledged(38))])
    }

    func testMissingPaintAckDoesNotDelayReleaseAndFailedClearLeavesCleanupDebt() throws {
        for reject in [true, false] {
            let setup = try Setup()
            let f = setup.device
            f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
            f.session.setKeyLighting(setup.request(red))
            f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
            f.session.setKeyLighting(setup.request(.clear))
            XCTAssertEqual(try messages(f).count, 1)
            try resume(f)
            let sent = try messages(f)
            XCTAssertEqual(sent.count, 2, "Do not wait for a paint ACK")
            let clearID = try XCTUnwrap(sent.last?["id"] as? Int)
            if reject {
                f.receive(#"{"id":\#(clearID),"error":{"code":400}}"#)
            } else {
                f.session.expireKeyLighting(connection: 1, requestID: clearID)
            }
            let expected: GlowStatus = reject ? .rejected : .unconfirmed
            guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == expected else {
                return XCTFail("Missing cleanup failure")
            }
            XCTAssertEqual(try messages(f).count, 2, "Reply failure does not schedule a physical retry")
            f.session.close {}
            let commands = try messages(f)
            XCTAssertEqual(commands.count, 3)
            let final = params(try XCTUnwrap(commands.last))
            XCTAssertEqual(Set(final.keys), ["e", "sa"])
            XCTAssertEqual(final["sa"] as? [Int], [23, 24])
            XCTAssertEqual(final["e"] as? Int, 0)
        }
    }

    func testLateClearAckCannotForgetARepaintOfTheSameIDs() throws {
        let setup = try Setup()
        let f = setup.device
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
        f.session.setKeyLighting(setup.request(.clear))
        try resume(f)
        let clearID = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        f.receive(#"{"m":"kb.sa","p":{"sa":24,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        try resume(f)
        let repainted = try messages(f)
        XCTAssertEqual(repainted.map { params($0)["e"] as? Int }, [1, 0, 1])
        f.receive(#"{"id":\#(clearID),"result":{"status":"ok"}}"#)
        guard case .keyLightingHistory(1, Fixture.first, let report)? = f.messages.last,
              report.restoring, report.status == .accepted else {
            return XCTFail("The old clear may not replace the new paint status")
        }
        f.session.close {}
        XCTAssertEqual(try messages(f).map { params($0)["e"] as? Int }, [1, 0, 1, 0])
    }

    func testOldLayerCleanupFailureReportsOnTheCurrentLayer() throws {
        let setup = try Setup()
        let f = setup.device
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
        let id = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        f.receive(#"{"id":\#(id),"error":{"code":400}}"#)
        guard case .keyLighting(1, Fixture.second, let report)? = f.messages.last, report.status == .rejected else {
            return XCTFail("Cleanup failure must remain visible after moving layers")
        }
    }

    func testZonePreviewAndMultipleKeyRepliesRemainDistinctOnTheDeviceSession() throws {
        let setup = try Setup(dim: true)
        let f = setup.device
        f.session.preview(.init(position: Fixture.first, connection: 1, transport: .bluetooth,
                                store: setup.store, snapshot: setup.snapshot, revision: 9))
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
        f.session.setKeyLighting(setup.request(.clear))
        try resume(f)
        let commands = try messages(f)
        XCTAssertEqual(commands.map { $0["method"] as? String }, ["lights.preview", "kb.sa.rgb", "kb.sa.rgb"])
        let ids = commands.compactMap { $0["id"] as? Int }
        guard ids.count == 3 else { return XCTFail("Missing request IDs") }
        let count = f.messages.count
        f.receive(#"{"id":\#(ids[2]),"method":"lights.preview","result":{"ok":1}}"#)
        XCTAssertEqual(f.messages.count, count)
        f.receive(#"{"id":\#(ids[0]),"method":"lights.preview","result":{"ok":1}}"#)
        guard case .glow(1, Fixture.first, .accepted)? = f.messages.last else { return XCTFail("Missing zone ACK") }
        f.receive(#"{"id":\#(ids[1]),"result":{"ok":1}}"#)
        guard case .keyLightingHistory(1, Fixture.first, let report)? = f.messages.last,
              !report.restoring, report.status == .accepted else {
            return XCTFail("The old paint ACK should finish the summary only")
        }
        f.receive(#"{"id":\#(ids[2]),"result":{"ok":1}}"#)
        guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == .accepted else { return XCTFail("Missing clear ACK") }
        f.session.close {}
        XCTAssertEqual(try messages(f).count, 3, "No redundant clear after accepted restoration")
    }

    func testZoneTimeoutLeavesKeyRepliesAndNewLayerPreviewIndependent() throws {
        let setup = try Setup(dim: true)
        let f = setup.device
        f.session.preview(.init(position: Fixture.first, connection: 1, transport: .bluetooth,
                                store: setup.store, snapshot: setup.snapshot, revision: 9))
        let firstZone = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        guard case .deadline(1, let request)? = f.jobs.last, request.id == firstZone else {
            return XCTFail("A zone preview needs a bounded reply deadline")
        }
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        let key = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        f.session.expire(request, connection: 1)
        guard case .glow(1, Fixture.first, .unconfirmed)? = f.messages.last else {
            return XCTFail("Missing timeout for the zone preview")
        }
        let timedOut = f.messages.count
        f.receive(#"{"id":\#(firstZone),"method":"lights.preview","result":{"ok":1}}"#)
        XCTAssertEqual(f.messages.count, timedOut, "A late zone ACK cannot turn a timeout into success")
        f.receive(#"{"id":\#(key),"result":{"ok":1}}"#)
        guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == .accepted else {
            return XCTFail("A zone timeout cannot cancel an outstanding key operation")
        }
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
        f.session.preview(.init(position: Fixture.second, connection: 1, transport: .bluetooth,
                                store: setup.store, snapshot: setup.snapshot, revision: 9))
        let secondZone = try XCTUnwrap(try messages(f).last?["id"] as? Int)
        guard case .glow(1, Fixture.second, .sent)? = f.messages.last else {
            return XCTFail("Missing new layer preview")
        }
        f.session.expire(request, connection: 1)
        f.receive(#"{"id":\#(secondZone),"result":{"ok":1}}"#)
        guard case .glow(1, Fixture.second, .accepted)? = f.messages.last else {
            return XCTFail("The old deadline affected the new layer")
        }
    }

    func testQueuedHeldPaintInAgentModeRequiresAnExclusiveContactAtSend() throws {
        enum Continuity: CaseIterable { case released, foreign, transferred }
        for continuity in Continuity.allCases {
            let setup = try Setup(mode: .agents, dim: true, bindHoldMic: true)
            let f = setup.device
            f.session.preview(.init(position: Fixture.first, connection: 1, transport: .bluetooth,
                                    store: setup.store, snapshot: setup.snapshot, revision: 9))
            f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
            f.session.setKeyLighting(setup.request(red, keys: [1]))
            f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#)
            f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
            f.session.setKeyLighting(setup.request(red))
            switch continuity {
            case .released: f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
            case .foreign: f.receive(#"{"m":"kb.sa","p":{"sa":2,"act":1}}"#)
            case .transferred:
                f.receive(#"{"m":"kb.sa","p":{"sa":24,"act":1}}"#)
                f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":0}}"#)
            }
            // Leave the app's corresponding clear delayed. The device has
            // already received the contacts, so it must reject stale paint.
            try resume(f)
            let groups = try messages(f).compactMap { params($0)["sa"] as? [Int] }
            let expected = continuity == .transferred ? [[1], [23, 24]] : [[1]]
            XCTAssertEqual(groups, expected, "\(continuity)")
        }
    }

    func testTimeoutRetainsFinalCleanupWithoutAddingOldAgentLightsToTheMic() {
        var ledger = KeyLightingReplies()
        func send(_ id: Int, _ ids: [Int], clear: Bool = false) {
            ledger.record(.init(request: LayerRequest(lightingID: id, method: .keys),
                                position: Fixture.second, ids: ids, clears: clear))
        }
        send(1, [18])
        send(2, [18], clear: true)
        send(3, [17])
        send(4, [17], clear: true)
        for id in 1...4 { XCTAssertNotNil(ledger.resolve(id, accepted: false)) }
        send(5, [23, 24])
        XCTAssertEqual(ledger.needsClear(ledger.ownedIDs), [23, 24])
        send(6, [23, 24], clear: true)
        XCTAssertNotNil(ledger.resolve(6, accepted: false))
        XCTAssertEqual(ledger.ownedIDs, [17, 18, 23, 24])
        XCTAssertTrue(ledger.needsClear(ledger.ownedIDs).isEmpty)

        // Painting the same key again must re-arm its release.
        send(7, [17])
        XCTAssertEqual(ledger.needsClear(ledger.ownedIDs), [17])
        send(8, [17], clear: true)
        XCTAssertNotNil(ledger.resolve(8, accepted: true))
        XCTAssertEqual(ledger.ownedIDs, [18, 23, 24])
    }

    func testSupersededPaintAndClearCannotFinishNewRequestsWithTheSameKeys() {
        var ledger = KeyLightingReplies()
        for id in 1...4 {
            ledger.record(.init(request: LayerRequest(lightingID: id, method: .keys),
                                position: Fixture.second, ids: [23, 24], clears: id.isMultiple(of: 2)))
        }
        for id in [2, 1] {
            XCTAssertEqual(ledger.resolve(id, accepted: true)?.latestOfKind, false)
        }
        XCTAssertEqual(ledger.ownedIDs, [23, 24])
        XCTAssertEqual(ledger.resolve(4, accepted: true)?.newest, true)
        let paint = ledger.resolve(3, accepted: true)
        XCTAssertEqual(paint?.newest, false)
        XCTAssertEqual(paint?.latestOfKind, true)
        XCTAssertTrue(ledger.ownedIDs.isEmpty)
    }

    func testLedgerBoundsOutstandingIDsAndCleanupOwnership() {
        var ledger = KeyLightingReplies()
        let owned = Array(1...13)
        for id in 1...100 where ledger.canPaint(owned) {
            ledger.record(.init(request: LayerRequest(lightingID: id, method: .keys),
                                position: Fixture.first, ids: owned, clears: false))
        }
        XCTAssertEqual(ledger.requests.count, 31)
        XCTAssertEqual(ledger.ownedIDs, owned)
        XCTAssertFalse(ledger.canPaint([14]))
        for id in 101...140 {
            ledger.record(.init(request: LayerRequest(lightingID: id, method: .keys),
                                position: Fixture.first, ids: owned, clears: true))
        }
        XCTAssertEqual(ledger.requests.count, 32)
        XCTAssertEqual(ledger.ownedIDs, owned)
        XCTAssertNil(ledger.resolve(101, accepted: true))
        XCTAssertTrue(ledger.needsClear(owned).isEmpty)
        XCTAssertNotNil(ledger.resolve(140, accepted: true))
        XCTAssertTrue(ledger.ownedIDs.isEmpty)
    }

    func testAnUnknownReplyTimesOutAndPartialWriteNeverAppendsAClear() throws {
        let setup = try Setup()
        let f = setup.device
        f.receive(#"{"m":"kb.sa","p":{"sa":23,"act":1}}"#)
        f.session.setKeyLighting(setup.request(red))
        let paint = try XCTUnwrap(try messages(f).last)
        f.session.expireKeyLighting(connection: 1, requestID: try XCTUnwrap(paint["id"] as? Int))
        guard case .keyLighting(1, Fixture.first, let report)? = f.messages.last, report.status == .unconfirmed else { return XCTFail("Missing timeout") }
        try resume(f)

        f.driver.failAtWrite = f.driver.writes.count + 2
        f.session.setKeyLighting(setup.request(.solid(color: 0x00ff00, brightness: 0.8)))
        XCTAssertFalse(f.lifetime.active)
        let failedAt = f.driver.writes.count
        f.session.close {}
        XCTAssertEqual(f.driver.writes.count, failedAt)
    }

    func messages(_ f: DeviceFixture) throws -> [[String: Any]] {
        var parser = MessageReassembler()
        return try f.driver.writes.dropFirst().flatMap { frame in
            let bytes = try XCTUnwrap(Report.Frame(report: frame))
            return try parser.append(bytes.payload).map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            }
        }
    }

    func params(_ message: [String: Any]) -> [String: Any] {
        message["params"] as? [String: Any] ?? [:]
    }

    func resume(_ f: DeviceFixture) throws {
        let ready = try XCTUnwrap(f.jobs.last { if case .keyLightingReady = $0 { return true }; return false })
        guard case .keyLightingReady(let connection, let id) = ready else { return XCTFail("Missing cooldown") }
        f.session.resumeKeyLighting(connection: connection, requestID: id)
    }

    struct Setup {
        let device: DeviceFixture
        let layout: InputLayout
        let store: PadPreferenceStore
        let snapshot: PadPreferenceStore.Snapshot

        init(mode: KeyLightingMode = .presses, dim: Bool = false, bindMic: Bool = false,
             bindHoldMic: Bool = false, reviewed: Bool = true) throws {
            device = try DeviceFixture()
            let zone = #"{"effect":"solid","color":42,"brightness":0.4,"speed":0.5,"magic":1}"#
            let keys = String(decoding: Fixture.keymap(), as: UTF8.self).replacingOccurrences(
                of: #"["A","B","C"]"#, with: #"["SA_23","SA_24","C"]"#).replacingOccurrences(
                of: #""id":8"#, with: #""id":8,"lights":{"backlight":\#(zone),"underglow":\#(zone)}"#).replacingOccurrences(
                of: #""id":3"#, with: #""id":3,"lights":{"backlight":\#(zone),"underglow":\#(zone)}"#)
            let api = #""SA_23":{"type":"API","name":"Mic","payload":{"id":"mic"}},"SA_24":{"type":"API","name":"Mic right","payload":{"id":"mic-right"}},"#
            let actions = String(decoding: Fixture.actions, as: UTF8.self).replacingOccurrences(
                of: #""SA_1":{"#, with: api + #""SA_1":{"#)
            let keymap = Data(keys.utf8)
            let smartActions = Data(actions.utf8)
            layout = try InputLayout(keymap: keymap, actions: smartActions)
            try keymap.write(to: device.cache.appendingPathComponent("keymap.json"))
            try smartActions.write(to: device.cache.appendingPathComponent("smart_actions.json"))
            var preferences = PadPreferences.initial
            preferences.setKeyLighting(mode, for: .bluetooth, layout: layout)
            preferences.setKeyLighting(.presses, for: .usb, layout: layout)
            preferences.layoutRevision = reviewed ? layout.revision : String(repeating: "0", count: 64)
            if bindMic {
                XCTAssertTrue(preferences.bind(PinnedFixture.one.reference,
                                               to: PhysicalKey(position: Fixture.first, number: 11), in: layout))
            }
            if bindHoldMic {
                let action = try XCTUnwrap(ActionID(rawValue: "fixture.hold"))
                let target = ActionReference(action: action, parameters: ["key": "mic"])
                XCTAssertTrue(preferences.bind(target, to: PhysicalKey(position: Fixture.first, number: 11),
                                               in: layout, trigger: .hold))
            }
            if dim { preferences.setGlow(.dim, for: .bluetooth, layout: layout) }
            store = PadPreferenceStore(url: device.root.appendingPathComponent("prefs/layout.json"))
            snapshot = try store.save(preferences, replacing: store.load())
            try device.ready()
        }

        func request(_ appearance: KeyLightingAppearance, keys: [Int] = [11, 12],
                     position: LayerPosition = Fixture.first, connection: UInt64 = 1,
                     layoutRevision: String? = nil, intent: LayerIntent = .init()) -> KeyLightingSelection {
            .init(position: position, connection: connection, layoutRevision: layoutRevision ?? layout.revision,
                  keys: keys, appearance: appearance, store: store, snapshot: snapshot,
                  settingsRevision: 9, intent: intent)
        }
    }
}

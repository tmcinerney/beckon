import XCTest
@testable import CreatorMicroMonitor

final class ProtocolRegressionTests: XCTestCase {
    private func decode(_ message: String, pending: LayerRequest? = nil) -> [PadEvent] {
        var wire = WireDecoder()
        var result: [PadEvent] = []
        var bytes = message.utf8[...]
        while !bytes.isEmpty {
            let chunk = bytes.prefix(Report.maxPayload)
            result += wire.receive([6, 2, UInt8(chunk.count)] + chunk, reportID: 6, pending: pending)
            bytes = bytes.dropFirst(chunk.count)
        }
        return result
    }

    func testTransportLossAndOverflowDiscardEveryObjectInTheDamagedReport() {
        var wire = WireDecoder()
        XCTAssertTrue(wire.receive([], reportID: 6).isEmpty)
        XCTAssertTrue(wire.damaged)
        let partial = [UInt8]([6, 2, 1, 123])
        XCTAssertTrue(wire.receive(partial, reportID: 6).isEmpty)
        // Fill exactly to the buffer limit. The next packet overflows, then
        // contains a nested press that must not escape as its own action.
        var remaining = MessageReassembler().limit - 1
        while remaining > 0 {
            let size = min(Report.maxPayload, remaining)
            let chunk = [6, 2, UInt8(size)] + Array(repeating: UInt8(32), count: size)
            _ = wire.receive(chunk, reportID: 6)
            remaining -= size
        }
        XCTAssertFalse(wire.damaged)
        let end = Array(#" {"m":"kb.sa","p":{"sa":1,"act":1}}"#.utf8)
        XCTAssertTrue(wire.receive([6, 2, UInt8(end.count)] + end, reportID: 6).isEmpty)
        XCTAssertTrue(wire.damaged)
    }

    func testOnlyCorrelatedRepliesCanSupplyStatus() {
        let read = LayerRequest(id: 7, layer: nil)
        let fields = #"{"layer_index":2,"profile_index":0}"#
        XCTAssertEqual(decode(#"{"m":"device.status","p":\#(fields)}"#, pending: read), [])
        XCTAssertEqual(decode(#"{"id":7,"result":\#(fields)}"#), [])
        for extra in [#""m":"device.status""#, #""m":null"#, #""method":null"#, #""p":{}"#, #""error":null"#] {
            XCTAssertEqual(decode(#"{"id":7,\#(extra),"result":\#(fields)}"#, pending: read), [], extra)
        }
        XCTAssertEqual(decode(#"{"id":7,"result":\#(fields)}"#, pending: read), [.reply(.status(7, Fixture.second))])
    }

    func testAFragmentCannotStartBeforeItsRequestOrCrossABrokenFrame() {
        var wire = WireDecoder()
        let read = LayerRequest(id: 7, layer: nil)
        func frame(_ body: String) -> [UInt8] { [6, 2, UInt8(body.utf8.count)] + body.utf8 }
        let prefix = frame(#"{"id":7,"result":{"layer_index":2,"#)
        let suffix = frame(#""profile_index":0}}"#)
        XCTAssertEqual(wire.receive(prefix, reportID: 6), [])
        XCTAssertEqual(wire.receive(suffix, reportID: 6, pending: read), [])
        XCTAssertEqual(wire.receive(prefix, reportID: 6, pending: read), [])
        XCTAssertEqual(wire.receive([6, 2, 3], reportID: 6, pending: read), [])
        XCTAssertEqual(wire.receive(suffix, reportID: 6, pending: read), [])
        XCTAssertEqual(wire.receive(prefix, reportID: 6, pending: read), [])
        XCTAssertEqual(wire.receive(suffix, reportID: 6, pending: read), [.reply(.status(7, Fixture.second))])
    }

    func testContradictoryResponsesAndMalformedEdgesAreInert() {
        let read = LayerRequest(id: 7, layer: nil)
        for body in [#"{"id":7,"result":{"layer_index":2,"profile_index":0,"status":"mystery"}}"#,
                     #"{"id":7,"result":{"layer_index":2,"profile_index":0},"error":{"code":404}}"#,
                     #"{"id":7,"result":{"layer_index":2,"profile_index":0},"params":{}}"#,
                     #"{"id":7,"error":false}"#, #"{"m":"v.oai.hid","p":{"k":"","act":1}}"#] {
            XCTAssertEqual(decode(body, pending: read), [], body)
        }
        XCTAssertEqual(decode(#"{"m":"kb.pl","id":7,"p":{"p":0,"l":2}}"#, pending: read), [.invalidLayer])
    }

    func testSetRequiresAnExplicitValidResult() {
        let set = LayerRequest(id: 7, layer: 1)
        for body in [#"{"id":7}"#, #"{"id":7,"result":null}"#, #"{"id":7,"result":{}}"#,
                     #"{"id":7,"m":"kb.sa","p":{"act":1,"sa":1}}"#, #"{"id":7,"result":{"ok":0}}"#,
                     #"{"id":7,"result":{"status":"unknown"}}"#, #"{"id":7,"method":"other","result":{"ok":1}}"#] {
            XCTAssertEqual(decode(body, pending: set), [], body)
        }
        for result in [#"{"ok":1}"#, #"{"status":"ok"}"#] {
            XCTAssertEqual(decode(#"{"id":7,"result":\#(result)}"#, pending: set), [.reply(.acknowledged(7))])
        }
    }

    func testMalformedSelectorInvalidatesAnOtherwiseReadyLayer() throws {
        for payload in [#"{"l":"2","p":0}"#, #"{"l":2,"p":true}"#, #"{"l":0,"p":0}"#, "null", "[]"] {
            var layers = LayerSwitch()
            layers.start(try Fixture.layout())
            _ = layers.consume(.layer(Fixture.first))
            let events = decode(#"{"m":"kb.pl","p":\#(payload)}"#)
            XCTAssertEqual(events, [.invalidLayer], payload)
            for event in events { _ = layers.consume(event) }
            XCTAssertNil(layers.active)
            layers.select(Fixture.second, from: Fixture.first)
            XCTAssertNil(layers.pending)
            XCTAssertFalse(layers.control.selectable)
        }
    }

    func testInitialStatusAndSensorNeverReleaseContacts() throws {
        for initial in [true, false] {
            var layers = LayerSwitch()
            layers.start(try Fixture.layout())
            let request = try XCTUnwrap(layers.pending)
            if !initial { _ = layers.consume(.layer(Fixture.first)) }
            _ = layers.consume(Fixture.down)
            _ = layers.consume(initial ? .reply(.status(request.id, Fixture.second)) : .layer(Fixture.second))
            XCTAssertEqual(layers.down, ["SA_1"])
            layers.select(Fixture.first, from: Fixture.second)
            XCTAssertNil(layers.pending)
            _ = layers.consume(Fixture.up)
            layers.select(Fixture.first, from: Fixture.second)
            XCTAssertEqual(layers.pending?.layer, 1)
        }
    }

    func testNoRequestIDReuseAcrossAThousandRequests() throws {
        let layout = try Fixture.layout()
        var layers = LayerSwitch(ids: LayerRequestIDs(last: 3))
        var ids = Set<Int>()
        layers.start(layout)
        for index in 0..<1_001 {
            let request = try XCTUnwrap(layers.pending)
            XCTAssertTrue(ids.insert(request.id).inserted, "Index \(index)")
            let active = index.isMultiple(of: 2) ? Fixture.first : Fixture.second
            _ = layers.consume(.layer(active))
            layers.select(active == Fixture.first ? Fixture.second : Fixture.first, from: active)
        }
    }

    func testReconnectedSessionCannotAcceptAnOldStatus() throws {
        let layout = try Fixture.layout()
        var old = LayerSwitch()
        old.start(layout)
        let stale = try XCTUnwrap(old.pending)
        var current = LayerSwitch()
        current.start(layout)
        let pending = try XCTUnwrap(current.pending)
        XCTAssertNotEqual(pending.id, stale.id)
        XCTAssertNil(current.consume(.reply(.status(stale.id, Fixture.second))))
        XCTAssertEqual(current.pending, pending)
        XCTAssertNil(current.active)
    }

    func testLongestIDFitsEverySupportedCommandAndExhaustionCannotWrap() throws {
        let last = Int(Int32.max)
        for target: Int? in [nil, 1, 2, 3, 4, 5, 6] {
            let request = LayerRequest(id: last, layer: target)
            let bytes = try XCTUnwrap(request.report())
            XCTAssertEqual(bytes.count, Report.size)
            let frame = try XCTUnwrap(Report.Frame(report: bytes))
            XCTAssertLessThanOrEqual(frame.payload.count, Report.maxPayload)
            XCTAssertTrue(String(decoding: frame.payload, as: UTF8.self).contains("\"id\":\(last)"))
        }
        let ids = LayerRequestIDs(last: last - 2)
        var layers = LayerSwitch(ids: ids)
        let layout = try Fixture.layout()
        layers.start(layout)
        _ = layers.consume(.layer(Fixture.first))
        layers.select(Fixture.second, from: Fixture.first)
        let change = try XCTUnwrap(layers.pending)
        XCTAssertEqual(change.id, last)
        XCTAssertEqual(layers.expired(change), .invalidLayer)
        XCTAssertNil(layers.pending)
        XCTAssertFalse(layers.control.selectable)
        var next = LayerSwitch(ids: ids)
        next.start(layout)
        _ = next.consume(.layer(Fixture.second))
        XCTAssertNil(next.pending)
        XCTAssertFalse(next.control.selectable)
    }

    func testInvalidLayerRefreshRequiresFreshStatusAndPreservesRawContacts() throws {
        var layers = LayerSwitch()
        layers.start(try Fixture.layout())
        let initial = try XCTUnwrap(layers.pending)
        _ = layers.consume(Fixture.down)
        _ = layers.consume(.invalidLayer)
        layers.refreshStatus()
        let fresh = try XCTUnwrap(layers.pending)
        XCTAssertNil(fresh.layer)
        XCTAssertNotEqual(fresh.id, initial.id)
        layers.refreshStatus()
        XCTAssertEqual(layers.pending, fresh)
        XCTAssertNil(layers.consume(.reply(.status(initial.id, Fixture.second))))
        XCTAssertNil(layers.active)
        XCTAssertFalse(layers.control.selectable)
        XCTAssertEqual(layers.consume(.reply(.status(fresh.id, Fixture.first))), .layer(Fixture.first))
        XCTAssertEqual(layers.down, ["SA_1"])
        layers.refreshStatus()
        XCTAssertNil(layers.pending)
    }

    func testMalformedSelectorRecoveryNeverRetriesOnLossOfContinuity() throws {
        for interruption: PadEvent? in [.invalidLayer, .layer(Fixture.first), nil] {
            var layers = LayerSwitch()
            layers.start(try Fixture.layout())
            _ = layers.consume(.layer(Fixture.first))
            _ = layers.consume(.invalidLayer)
            layers.refreshStatus()
            let fresh = try XCTUnwrap(layers.pending)
            if let interruption { _ = layers.consume(interruption) }
            else { _ = layers.expired(fresh) }
            for _ in 0..<3 {
                _ = layers.consume(.invalidLayer)
                layers.refreshStatus()
                XCTAssertNil(layers.pending)
                _ = layers.consume(.layer(Fixture.second))
                XCTAssertNil(layers.active)
                XCTAssertFalse(layers.control.selectable)
            }
            XCTAssertNil(layers.consume(.reply(.status(fresh.id, Fixture.first))))
            XCTAssertNil(layers.active)
        }
    }

    func testSplitRouteNeedsReleaseAfterLayerChangeOrCountReset() throws {
        for reset in [true, false] {
            var session = try Fixture.session()
            session.receive(Fixture.down, connection: 1, at: 0)
            if reset { session.resetCounts() }
            else { session.receive(.layer(Fixture.second), connection: 1, at: 1) }
            session.receive(Fixture.down, connection: 1, at: 2)
            session.receive(Fixture.up, connection: 1, at: 3)
            XCTAssertEqual(session.completed, 0)
            session.receive(Fixture.down, connection: 1, at: 4)
            session.receive(Fixture.up, connection: 1, at: 5)
            XCTAssertEqual(session.completed, 1)
        }
    }

    func testTimerFirstNeverLeavesAHoldAfterEarlierRelease() {
        var rehearsal = PressRehearsal()
        rehearsal.down(at: 0)
        rehearsal.advance(to: 300)
        rehearsal.up(at: 299)
        rehearsal.advance(to: 600)
        XCTAssertEqual(rehearsal.state, .idle)
        XCTAssertEqual(rehearsal.holds, 0)
        XCTAssertEqual(rehearsal.taps, 1)
    }
}

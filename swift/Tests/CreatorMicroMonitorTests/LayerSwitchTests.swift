import XCTest
import IOKit
@testable import CreatorMicroMonitor

final class LayerSwitchTests: XCTestCase {
    private var first: LayerPosition { Fixture.first }
    private var second: LayerPosition { Fixture.second }

    private func ready() throws -> LayerSwitch {
        var s = LayerSwitch(ids: LayerRequestIDs(last: 998))
        s.start(try Fixture.layout())
        XCTAssertEqual(s.control, .reading)
        XCTAssertNil(s.active)
        XCTAssertEqual(s.consume(.reply(.status(999, first))), .layer(first))
        XCTAssertEqual(s.control, .ready)
        XCTAssertNil(s.pending)
        return s
    }

    func testSingleReportCommandsOmitProfileAndUsePositions() throws {
        var s = try ready()
        s.select(second, from: first)
        let set = try XCTUnwrap(s.pending)
        XCTAssertEqual(set.id, 1000)
        XCTAssertEqual(set.layer, 2)
        let read = LayerRequest(id: 15, layer: nil)
        for (request, expected) in [
            (set, #"{"method":"kb.pl.set","id":1000,"params":{"l":2}}"#),
            (read, #"{"method":"device.status","id":15}"#)
        ] {
            let bytes = try XCTUnwrap(request.report())
            XCTAssertEqual(bytes.count, 64)
            let frame = try XCTUnwrap(Report.Frame(report: bytes))
            XCTAssertEqual(frame.channel, .rpc)
            XCTAssertEqual(String(decoding: frame.payload, as: UTF8.self), "\r\n" + expected + "\r\n")
        }
        let maxID = LayerRequestIDs.maximum
        let status = "\r\n" + #"{"method":"device.status","id":2147483647}"# + "\r\n"
        let selection = "\r\n" + #"{"method":"kb.pl.set","id":2147483647,"params":{"l":6}}"# + "\r\n"
        let statusBytes: [UInt8] = [6, 2, 46] + status.utf8 + Array(repeating: 0, count: 15)
        let selectionBytes: [UInt8] = [6, 2, 59] + selection.utf8 + [0, 0]
        XCTAssertEqual(LayerRequest(id: maxID, layer: nil).report(), statusBytes)
        XCTAssertEqual(LayerRequest(id: maxID, layer: 6).report(), selectionBytes)

        for layer in [-1, 0, 7] { XCTAssertNil(LayerRequest(id: 1, layer: layer).report()) }
        for id in [0, Int(Int32.max) + 1] { XCTAssertNil(LayerRequest(id: id, layer: 1).report()) }
    }

    func testStatusRepliesMustMatchTheRequest() throws {
        var wire = WireDecoder()
        let request = LayerRequest(id: 33, layer: nil)
        func input(_ text: String) -> [PadEvent] {
            var events: [PadEvent] = []
            let data = Array(text.utf8)
            for offset in stride(from: 0, to: data.count, by: 31) {
                let part = Array(data.dropFirst(offset).prefix(31))
                events += wire.receive([6, 2, UInt8(part.count)] + part, reportID: 6, pending: request)
            }
            return events
        }
        let fields = #""result":{"layer_index":1,"profile_index":0}"#
        XCTAssertEqual(input(#"{"id":3,\#(fields)}"#), [])
        XCTAssertEqual(input(#"{"id":33,"method":"other",\#(fields)}"#), [])
        XCTAssertEqual(input(#"{"id":33,"result":{"layer_index":0,"profile_index":0}}"#), [])
        XCTAssertEqual(input(#"{"id":33,"result":{"layer_index":1}}"#), [])
        XCTAssertEqual(input(#"{"id":33,"error":{"code":400}}"#), [.reply(.rejected(33))])
        XCTAssertEqual(input(#"{"id":33,"method":"device.status",\#(fields)}"#), [.reply(.status(33, first))])
    }

    func testBatteryIsOptionalRangeCheckedAndOnlyReadFromTheMatchedStatus() throws {
        let read = LayerRequest(id: 4, layer: nil)
        func decode(_ fields: String, _ request: LayerRequest? = nil) -> PadEvent? {
            let json = #"{"id":4,"result":{"layer_index":1,"profile_index":0,\#(fields)}}"#
            return WireDecoder.decode(Data(json.utf8), pending: request)
        }
        let fields = #""battery":74,"is_charging":false"#
        XCTAssertNil(decode(fields))
        XCTAssertNil(decode(fields, LayerRequest(id: 4, layer: 2)))
        XCTAssertEqual(decode(fields, read),
                       .reply(.status(4, Fixture.first, power: PadPower(percent: 74, charging: false))))
        XCTAssertEqual(decode(#""battery":101,"is_charging":true"#, read),
                       .reply(.status(4, Fixture.first, power: PadPower(percent: nil, charging: true))))
        XCTAssertEqual(decode(#""battery":"82","is_charging":1"#, read), .reply(.status(4, Fixture.first)))
        XCTAssertNil(PadPower(percent: -1, charging: nil))
        XCTAssertEqual(PadPower(percent: 0, charging: nil)?.percent, 0)
    }

    func testAcknowledgementWaitsForNotificationAndCannotReplay() throws {
        var s = try ready()
        s.select(second, from: first)
        let pending = try XCTUnwrap(s.pending)
        XCTAssertNil(s.consume(.reply(.acknowledged(pending.id))))
        // A late duplicate response cannot reopen selection while confirmation is pending.
        XCTAssertNil(s.consume(.reply(.rejected(pending.id))))
        XCTAssertEqual(s.active, first)
        XCTAssertEqual(s.control, .changing(second))
        s.select(first, from: first)
        XCTAssertEqual(s.pending, pending)
        XCTAssertEqual(s.consume(.layer(second)), .layer(second))
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.control, .ready)
        XCTAssertNil(s.expired(pending))
        XCTAssertNil(s.consume(.reply(.status(999, first))))
        XCTAssertEqual(s.active, second)
    }

    func testSingleReadbackOnTimeoutNoSecondSet() throws {
        var s = try ready()
        s.select(second, from: first)
        let change = try XCTUnwrap(s.pending)
        XCTAssertNil(s.expired(change))
        let read = try XCTUnwrap(s.pending)
        XCTAssertNil(read.layer)
        XCTAssertNotEqual(read.id, change.id)
        XCTAssertNil(s.consume(.reply(.rejected(change.id))))
        XCTAssertNil(s.expired(change))
        XCTAssertEqual(s.expired(read), .invalidLayer)
        XCTAssertNil(s.pending)
        XCTAssertNil(s.active)
        XCTAssertEqual(s.control, .unconfirmed)
        XCTAssertNil(s.consume(.reply(.status(read.id, first))))
        s.select(second, from: first)
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.consume(.layer(second)), .layer(second))
        XCTAssertEqual(s.control, .ready)
    }

    func testReadbackConfirmsChangeAfterLostNotification() throws {
        var s = try ready()
        s.select(second, from: first)
        let request = try XCTUnwrap(s.pending)
        XCTAssertNil(s.expired(request))
        let read = try XCTUnwrap(s.pending)
        let response = Data(#"{"id":\#(read.id),"result":{"layer_index":2,"profile_index":0}}"#.utf8)
        let reply = try XCTUnwrap(WireDecoder.decode(response, pending: read))
        XCTAssertEqual(s.consume(reply), .layer(second))
        XCTAssertEqual(s.active, second)
        XCTAssertEqual(s.control, .ready)
        XCTAssertNil(s.pending)
        XCTAssertNil(s.expired(read))
    }

    func testSensorWinsAgainstSlowInitialStatusAndInvalidatesUnknownLayer() throws {
        var s = LayerSwitch()
        s.start(try Fixture.layout())
        let read = try XCTUnwrap(s.pending)
        XCTAssertEqual(s.consume(.layer(second)), .layer(second))
        XCTAssertNil(s.consume(.reply(.status(read.id, first))))
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.active, second)
        let unknown = LayerPosition(profile: 0, layer: 6)
        XCTAssertEqual(s.consume(.layer(unknown)), .layer(unknown))
        XCTAssertFalse(s.control.selectable)
        s.select(second, from: unknown)
        XCTAssertNil(s.pending)
        XCTAssertEqual(s.consume(.invalidLayer), .invalidLayer)
        XCTAssertNil(s.active)
    }

    private func layoutWithSavedSeventhLayer() throws -> InputLayout {
        let layers = (1...7).map { layer in
            #"{"name":"Layer \#(layer)","layout":{"keymap":[["SA_1","SA_2"],["A","B","C","D"],["E","F","G","H"],["I","J","K"]]}}"#
        }.joined(separator: ",")
        let map = Data(#"{"profiles":[{"name":"Example","layers":[\#(layers)]}]}"#.utf8)
        return try InputLayout(keymap: map, actions: Fixture.actions)
    }

    func testOutOfRangeSensorClearsLiveLayerAndPreservesRawHolds() throws {
        let layout = try layoutWithSavedSeventhLayer()
        let seventh = LayerPosition(profile: 0, layer: 7)
        XCTAssertNotNil(layout[seventh], "The saved layer remains available in Browse")
        var s = LayerSwitch()
        s.start(layout)
        XCTAssertEqual(s.consume(.layer(first)), .layer(first))
        _ = s.consume(Fixture.down)

        let body = Data(#"{"m":"kb.pl","p":{"p":0,"l":7}}"#.utf8)
        let sensor = try XCTUnwrap(WireDecoder.decode(body, pending: nil))
        XCTAssertEqual(s.consume(sensor), .invalidLayer)
        XCTAssertNil(s.active)
        XCTAssertEqual(s.control, .unconfirmed)
        XCTAssertEqual(s.down, ["SA_1"])

        s.refreshStatus()
        let recovery = try XCTUnwrap(s.pending)
        let sixth = LayerPosition(profile: 0, layer: 6)
        XCTAssertEqual(s.consume(.reply(.status(recovery.id, sixth))), .layer(sixth))
        XCTAssertEqual(s.control, .ready)
        XCTAssertEqual(s.down, ["SA_1"])
    }

    func testOutOfRangeInitialAndRecoveryStatusCannotConfirmSavedLayer() throws {
        let layout = try layoutWithSavedSeventhLayer()
        for recovering in [false, true] {
            var s = LayerSwitch()
            s.start(layout)
            if recovering {
                _ = s.consume(.layer(first))
                _ = s.consume(.invalidLayer)
                s.refreshStatus()
            }
            let read = try XCTUnwrap(s.pending)
            let body = Data(#"{"id":\#(read.id),"result":{"layer_index":7,"profile_index":0}}"#.utf8)
            let status = try XCTUnwrap(WireDecoder.decode(body, pending: read))
            XCTAssertNil(s.consume(status))
            XCTAssertNil(s.active)
            XCTAssertEqual(s.control, .unconfirmed)
            XCTAssertNil(s.pending)
            s.refreshStatus()
            XCTAssertNil(s.pending)

            let laterSensor = s.consume(.layer(second))
            if recovering {
                XCTAssertEqual(laterSensor, .invalidLayer, "Failed recovery requires a reload")
                XCTAssertNil(s.active)
            } else {
                XCTAssertEqual(laterSensor, .layer(second), "A valid selector can establish the first live layer")
                XCTAssertEqual(s.control, .ready)
            }
        }
    }

    func testRejectOrMismatchedReadbackKeepsReportedLayer() throws {
        var s = try ready()
        s.select(second, from: first)
        let rejected = try XCTUnwrap(s.pending)
        let body = Data(#"{"id":1000,"result":{"status":"unsupported"}}"#.utf8)
        XCTAssertEqual(WireDecoder.decode(body, pending: rejected), .reply(.rejected(1000)))
        XCTAssertNil(s.consume(.reply(.rejected(rejected.id))))
        XCTAssertEqual(s.control, .rejected)
        XCTAssertEqual(s.active, first)
        s.select(second, from: first)
        XCTAssertNil(s.expired(try XCTUnwrap(s.pending)))
        let read = try XCTUnwrap(s.pending)
        XCTAssertEqual(s.consume(.reply(.status(read.id, first))), .layer(first))
        XCTAssertEqual(s.active, first)
        XCTAssertEqual(s.control, .different)
    }

    func testHoldStaleViewAndForeignProfileBlockSwitch() throws {
        var s = try ready()
        for p in [first, LayerPosition(profile: 1, layer: 2), LayerPosition(profile: 0, layer: 3)] {
            s.select(p, from: first)
            XCTAssertNil(s.pending)
        }
        s.select(second, from: second)
        XCTAssertNil(s.pending)
        _ = s.consume(.edge(route: "unknown", down: true))
        s.select(second, from: first)
        XCTAssertNil(s.pending)
        _ = s.consume(.edge(route: "unknown", down: false))
        s.select(second, from: first)
        XCTAssertEqual(s.pending?.layer, 2)
        XCTAssertEqual(s.failed(), .invalidLayer)
        XCTAssertFalse(s.control.selectable)
    }

    func testDisconnectResetsSelectionAndOldCallbacksCannotEnableIt() throws {
        var s = try Fixture.session()
        s.update(.ready, keyHeld: false, connection: 1)
        XCTAssertTrue(s.canSelectLayer)
        s.update(.ready, keyHeld: true, connection: 1)
        XCTAssertFalse(s.canSelectLayer)
        s.disconnect(.waiting)
        s.attach(2, cache: .success(try Fixture.layout()))
        s.update(.ready, keyHeld: false, connection: 1)
        XCTAssertNil(s.active)
        XCTAssertFalse(s.canSelectLayer)
        XCTAssertEqual(s.control, .browseOnly)
    }
}

private final class FakePad: PadFeed {
    func select(_ request: LayerSelection) {}
}

final class PadMonitorLifecycleTests: XCTestCase {
    func testPermissionFailureSurvivesEmptyDeviceListAfterOpen() {
        XCTAssertEqual(PadOpen.failure(kIOReturnNotPermitted, keyboard: false, granted: false), .needsAccess)
        XCTAssertEqual(PadOpen.failure(kIOReturnNotPrivileged, keyboard: false, granted: true), .needsAccess)
        XCTAssertEqual(PadOpen.failure(kIOReturnError, keyboard: true, granted: false), .needsAccess)
        XCTAssertEqual(PadOpen.failure(kIOReturnError, keyboard: true, granted: true), .unavailable)
        XCTAssertEqual(PadOpen.failure(kIOReturnError, keyboard: false, granted: false), .unavailable)
    }

    @MainActor
    func testRetryReplacesFailedSourceAndDropsLateCallback() async throws {
        var feeds: [@Sendable (Message) -> Void] = []
        let monitor = PadMonitor { callback in
            feeds.append(callback)
            return FakePad()
        }
        func drain() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        monitor.start()
        monitor.start()
        XCTAssertEqual(feeds.count, 1)
        feeds[0](.link(.needsAccess))
        await drain()
        XCTAssertEqual(monitor.session.link, .needsAccess)
        monitor.start()
        XCTAssertEqual(feeds.count, 2)
        feeds[0](.link(.unavailable))
        feeds[1](.connected(2, .bluetooth, .success(try Fixture.layout())))
        await drain()
        XCTAssertEqual(monitor.session.link, .connected)
        monitor.stop()
        feeds[1](.activity(2, .layer(Fixture.first), 10, .ready, false))
        await drain()
        XCTAssertEqual(monitor.session.link, .stopped)
        XCTAssertNil(monitor.session.active)
    }
}

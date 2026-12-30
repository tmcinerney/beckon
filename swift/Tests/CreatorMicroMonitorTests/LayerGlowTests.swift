import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class LayerGlowTests: XCTestCase {
    private let preset = #"""
        {"underglow":{"effect":"breath","color":16711878,"brightness":0.82,"speed":0.3,"magic":0.35},
         "backlight":{"effect":"solid","color":42,"brightness":0.12,"speed":0.5,"magic":1}}
        """#

    private func reports(_ frames: [[UInt8]]) throws -> [String: Any] {
        var assembler = MessageReassembler()
        var objects = [[UInt8]]()
        for bytes in frames {
            XCTAssertEqual(bytes.count, Report.size)
            let frame = try XCTUnwrap(Report.Frame(report: bytes))
            XCTAssertEqual(frame.channel, .rpc)
            XCTAssertTrue(bytes.dropFirst(3 + frame.payload.count).allSatisfy { $0 == 0 })
            objects += assembler.append(frame.payload)
        }
        XCTAssertTrue(assembler.isEmpty)
        XCTAssertEqual(objects.count, 1)
        let data = Data(try XCTUnwrap(objects.first))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func prepare(_ f: DeviceFixture, mode: GlowMode = .dim,
                         available: Bool = true) throws -> GlowSelection {
        let input = String(decoding: Fixture.keymap(), as: UTF8.self)
        let text = available ? input.replacingOccurrences(of: #""id":8"#, with: #""id":8,"lights":\#(preset)"#) : input
        let layout = try InputLayout(keymap: Data(text.utf8), actions: Fixture.actions)
        try Data(text.utf8).write(to: f.cache.appendingPathComponent("keymap.json"))
        try f.ready()
        var draft = PadPreferences.initial
        draft.setGlow(mode, for: .bluetooth, layout: layout)
        draft.setGlow(.saved, for: .usb, layout: layout)
        let store = PadPreferenceStore(url: f.root.appendingPathComponent("prefs/layout.json"))
        let saved = try store.save(draft, replacing: store.load())
        XCTAssertEqual(try store.load().preferences, draft)
        return GlowSelection(position: Fixture.first, connection: 1, transport: .bluetooth,
                             store: store, snapshot: saved, revision: 3)
    }

    func testOnlyKnownPresetsAndLightingRequestsCanProduceFrames() throws {
        let lights = try JSONDecoder().decode(PadSavedLighting.self, from: Data(preset.utf8))
        let request = LayerRequest(lightingID: LayerRequestIDs.maximum)
        XCTAssertNil(request.report())
        XCTAssertNil(LayerGlow(.unknown, mode: .saved, request: request))
        XCTAssertNil(LayerGlow(lights, mode: .device, request: request))
        XCTAssertNil(LayerGlow(lights, mode: .dim, request: .init(id: 4, layer: 2)))
        XCTAssertNil(LayerGlow(lights, mode: .dim, request: .init(lightingID: 0)))
        var incomplete = preset.replacingOccurrences(of: #""speed":0.3"#, with: #""speed":2"#)
        var saved = try JSONDecoder().decode(PadSavedLighting.self, from: Data(incomplete.utf8))
        XCTAssertNil(LayerGlow(saved, mode: .dim, request: request))
        incomplete = preset.replacingOccurrences(of: #""solid""#, with: #""off""#)
        saved = try JSONDecoder().decode(PadSavedLighting.self, from: Data(incomplete.utf8))
        let payload = try reports(XCTUnwrap(LayerGlow(saved, mode: .saved, request: request)?.reports()))
        XCTAssertEqual(payload["id"] as? Int, request.id)
        let params = try XCTUnwrap(payload["params"] as? [String: [String: Any]])
        XCTAssertEqual(params["backlight"]?["effect"] as? String, "off")
        XCTAssertEqual(params["underglow"]?["brightness"] as? Double, 0.82)
    }

    func testDimPreviewOutputMatchesWireBytesAtTheLargestRequestID() throws {
        let lights = try JSONDecoder().decode(PadSavedLighting.self, from: Data(preset.utf8))
        let request = LayerRequest(lightingID: LayerRequestIDs.maximum)
        let first = "\r\n" + #"{"id":2147483647,"method":"lights.preview","params":{"backl"#
        let second = #"ight":{"brightness":0.12,"color":42,"effect":"solid","magic":"#
        let third = #"1,"speed":0.5},"underglow":{"brightness":0.25,"color":1671187"#
        let last = #"8,"effect":"breath","magic":0.35,"speed":0.3}}}"# + "\r\n"
        let expected: [[UInt8]] = [
            [6, 2, 61] + first.utf8,
            [6, 2, 61] + second.utf8,
            [6, 2, 61] + third.utf8,
            [6, 2, 49] + last.utf8 + Array(repeating: 0, count: 12),
        ]
        XCTAssertEqual(LayerGlow(lights, mode: .dim, request: request)?.reports(), expected)
    }

    func testOneDimPreviewCapsBrighterZonesOnlyAndCorrelatesTheReply() throws {
        let f = try DeviceFixture()
        let change = try prepare(f)
        f.session.preview(change)
        let count = f.driver.writes.count
        XCTAssertGreaterThan(count, 2)
        let message = try reports(Array(f.driver.writes.dropFirst()))
        XCTAssertEqual(message["method"] as? String, "lights.preview")
        let id = try XCTUnwrap(message["id"] as? Int)
        let zones = try XCTUnwrap(message["params"] as? [String: [String: Any]])
        XCTAssertEqual(Set(zones.keys), ["backlight", "underglow"])
        XCTAssertEqual(zones["underglow"]?["brightness"] as? Double, 0.25)
        XCTAssertEqual(zones["underglow"]?["color"] as? Int, 16711878)
        XCTAssertEqual(zones["underglow"]?["effect"] as? String, "breath")
        XCTAssertEqual(zones["backlight"]?["brightness"] as? Double, 0.12)
        guard case .glow(1, Fixture.first, .sent)? = f.messages.last else { return XCTFail("Missing sent state") }
        let before = f.messages.count
        f.receive(#"{"id":\#(id+1),"result":{"ok":1}}"#)
        f.receive(#"{"id":\#(id),"method":"device.status","result":{"ok":1}}"#)
        XCTAssertEqual(f.messages.count, before)
        f.receive(#"{"id":\#(id),"result":{"ok":1}}"#)
        guard case .glow(1, Fixture.first, .accepted)? = f.messages.last else { return XCTFail("Missing acknowledgement") }
        f.session.preview(change)
        f.receive(#"{"id":\#(id),"error":{"code":403}}"#)
        XCTAssertEqual(f.messages.count, before + 1)
        XCTAssertEqual(f.driver.writes.count, count)
        f.select()
        let check = try f.check()
        f.session.finish(check, revision: check.readRevision())
        XCTAssertEqual(f.driver.writes.count, count + 1)
    }

    func testRejectedOrMissingPresetNeverRetriesAndShortWriteRetiresTheSession() throws {
        let f = try DeviceFixture()
        let change = try prepare(f)
        f.session.preview(change)
        let count = f.driver.writes.count
        let id = try XCTUnwrap(reports(Array(f.driver.writes.dropFirst()))["id"] as? Int)
        f.receive(#"{"id":\#(id),"error":{"code":400}}"#)
        guard case .glow(1, Fixture.first, .rejected)? = f.messages.last else { return XCTFail("Missing rejection") }
        XCTAssertEqual(f.driver.writes.count, count)

        let partial = try DeviceFixture()
        let update = try prepare(partial)
        partial.driver.failAtWrite = 3
        partial.session.preview(update)
        XCTAssertFalse(partial.lifetime.active)
        partial.select()
        XCTAssertTrue(partial.jobs.isEmpty)
        XCTAssertEqual(partial.driver.writes.count, 3)
        guard case .link(.unavailable)? = partial.messages.last else { return XCTFail("Expected stop") }

        let empty = try DeviceFixture()
        let unavailable = try prepare(empty, available: false)
        empty.session.preview(unavailable)
        XCTAssertEqual(empty.driver.writes.count, 1)
        guard case .glow(1, Fixture.first, .unavailable)? = empty.messages.last else { return XCTFail("Missing preset") }
    }

    func testNoWriteOnControllerChangeOrStaleConnectionLayerSettingsTransportOrLayout() throws {
        for scenario in ["owner", "cancel", "settings", "layout", "layer", "held", "unplug", "transport", "device"] {
            let f = try DeviceFixture()
            var change = try prepare(f, mode: scenario == "device" ? .device : .saved)
            switch scenario {
            case "owner": f.otherController = true
            case "cancel": change.intent.cancel()
            case "settings": _ = try change.store.save(.initial, replacing: change.snapshot)
            case "layout": try Fixture.keymap().write(to: f.cache.appendingPathComponent("keymap.json"), options: .atomic)
            case "layer": f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
            case "held": f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#)
            case "unplug": f.driver.input?(.removed(1))
            case "transport":
                change = GlowSelection(position: change.position, connection: 1, transport: .usb,
                                       store: change.store, snapshot: change.snapshot, revision: 3)
            default: break
            }
            f.session.preview(change)
            XCTAssertEqual(f.driver.writes.count, 1, scenario)
        }
    }

    func testTurningOffOneDirectionOfflineKeepsOtherSettingsAndCannotEnableNewOnes() throws {
        let layout = try Fixture.layout()
        var original = PadPreferences.initial
        original.setFollowing(true, layout: layout)
        original.setFocusing(true, layout: layout)
        original.setGlow(.dim, for: .bluetooth, layout: layout)
        var offline = original
        offline.setFocusing(false, layout: nil)
        XCTAssertFalse(offline.focusLinkedApplications)
        XCTAssertTrue(offline.followApplications)
        XCTAssertEqual(offline.bluetoothGlow, .dim)
        XCTAssertEqual(offline.layoutRevision, original.layoutRevision)
        XCTAssertTrue(offline.canSaveOffline(over: original))
        XCTAssertFalse(original.canSaveOffline(over: offline))
        offline.setFocusing(true, layout: nil)
        XCTAssertFalse(offline.focusLinkedApplications)
        offline.setGlow(.saved, for: .usb, layout: nil)
        XCTAssertEqual(offline.usbGlow, .device)
        offline.setGlow(.saved, for: .usb, layout: layout)
        XCTAssertFalse(offline.canSaveOffline(over: original))
    }

    func testDisablingBothDirectionsKeepsLightingAndResettingLightingRestoresOldFormat() throws {
        let layout = try Fixture.layout()
        var p = PadPreferences.initial
        p.setFollowing(true, layout: layout)
        p.setFocusing(true, layout: layout)
        p.setGlow(.dim, for: .bluetooth, layout: layout)
        p.setFollowing(false, layout: layout)
        XCTAssertTrue(p.focusLinkedApplications)
        p.setFocusing(false, layout: layout)
        XCTAssertTrue(p.hasLayerSettings)
        XCTAssertFalse(p.hasAppLinks)
        XCTAssertEqual(p.layoutRevision, layout.revision)
        XCTAssertEqual(p.glow(for: .usb), .device)
        XCTAssertEqual(p.glow(for: .bluetooth), .dim)
        p.setGlow(.device, for: .bluetooth, layout: nil)
        XCTAssertEqual(p, .initial)
        let restored = try JSONEncoder().encode(PadPreferenceDocument(p))
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: restored) as? [String: Any])
        XCTAssertEqual(Set(keys.keys), ["version", "wideCaps", "followApplications"])
    }
}

import BeckonActions
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class BindingFormatTests: XCTestCase {
    func testColorStaysOnOneLayerAndOneKeyAcrossGestureAndTargetChanges() throws {
        let map = try Fixture.layout()
        var prefs = PadPreferences.initial
        for key in [PinnedFixture.first, PinnedFixture.second, PinnedFixture.otherLayer] {
            XCTAssertTrue(prefs.bind(PinnedFixture.one.reference, to: key, in: map))
        }
        let original = try XCTUnwrap(prefs.binding(for: PinnedFixture.first))
        let style = BindingLight(color: 0x00abff, effect: .breathe, brightness: 0.42, speed: 0.24)
        XCTAssertTrue(prefs.setLight(style, for: .working, on: original, in: map))
        XCTAssertFalse(prefs.setLight(nil, for: .working, on: original, in: map), "Reject a stale editor")
        XCTAssertTrue(prefs.bind(PinnedFixture.two.reference, to: original.id, in: map))
        let pin = try XCTUnwrap(prefs.binding(for: original.id))
        XCTAssertTrue(prefs.changeGesture(.doubleTap, for: pin, in: map))
        XCTAssertEqual(prefs.binding(for: original.id)?.light(for: .working), style)
        XCTAssertEqual(prefs.bindings.filter(\.hasCustomLighting).map(\.id), [original.id])
        XCTAssertEqual(prefs.usbKeyLighting, .off)
        XCTAssertEqual(prefs.bluetoothKeyLighting, .off)
        let data = try JSONEncoder().encode(PadPreferenceDocument(prefs))
        XCTAssertEqual(try PadPreferenceDocument.decode(data), prefs)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("#00ABFF"))
        for (key, bad) in [("working", "otherKey"), ("#00ABFF", "#111"), ("0.42", "2.1"),
                           ("0.24", "-1"), ("breathe", "snake"), (#""color":"#, #""x":4,"color":"#),
                           (#""color":"#, ##""color":"#123456","color":"##)] {
            let malformed = json.replacingOccurrences(of: key, with: bad)
            XCTAssertNotEqual(malformed, json)
            XCTAssertThrowsError(try PadPreferenceDocument.decode(Data(malformed.utf8)))
        }
        let current = try XCTUnwrap(prefs.binding(for: original.id))
        XCTAssertTrue(prefs.setLight(nil, for: .working, on: current, in: map))
        XCTAssertFalse(prefs.bindings.contains(where: \.hasCustomLighting))
    }

    func testLightOverrideCanBeDisabledIndependentlyWithoutHidingUnknownStatus() throws {
        let map = try Fixture.layout()
        var prefs = PadPreferences.initial
        XCTAssertTrue(prefs.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: map))
        let original = try XCTUnwrap(prefs.binding(for: PinnedFixture.first))
        XCTAssertTrue(prefs.setLight(.init(color: 0, effect: .off), for: .press, on: original, in: map))
        let pin = try XCTUnwrap(prefs.binding(for: original.id))
        XCTAssertNil(KeyIndicator.press.physical(mode: .agents, transport: .usb, binding: pin))
        XCTAssertNil(KeyIndicator.agent(.init(phase: .unknown, focused: true)).light(for: pin))
        for event in BindingLight.Event.allCases where event != .press {
            let indicator = event.indicator(for: .tap)
            XCTAssertEqual(indicator.event, event)
            XCTAssertNotNil(indicator.light(for: pin))
        }
        XCTAssertEqual(BindingLight.Event.press.indicator(for: .hold), .shortcut)
        XCTAssertEqual(BindingLight.Event.press.indicator(for: .tap), .press)
    }

    func testRexOnlyFileRetainsOriginalShapeIncludingV1Destinations() throws {
        let target = PinnedFixture.one
        let revision = try Fixture.layout().revision
        // A 0.5.1 file authored independently of the current encoder.
        let fixture = Data("""
        {"version":1,"wideCaps":[[11,12]],"followApplications":false,"rexBindings":[
          {"profile":0,"layer":1,"keys":[1],"layoutRevision":"\(revision)",
           "target":{"hostID":"\(target.hostID)","sessionID":"\(target.sessionID)",
                     "windowID":"\(target.windowID)","blockID":"\(target.blockID)","program":"demo"}}
        ]}
        """.utf8)
        let decoded = try PadPreferenceDocument.decode(fixture)
        XCTAssertEqual(decoded.binding(for: PinnedFixture.first)?.target, target.reference)
        let rewritten = try JSONEncoder().encode(PadPreferenceDocument(decoded))
        let before = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture) as? NSDictionary)
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: rewritten) as? NSDictionary)
        XCTAssertEqual(before, after)
    }

    func testProviderDataRoundTripRejectsDuplicateFieldsUnknownFieldsAndConflictingLists() throws {
        let action = try XCTUnwrap(ActionID(rawValue: "fixture.note"))
        let target = ActionReference(action: action, parameters: ["document": "local:42", "scope": "A\"B"])
        var preferences = PadPreferences.initial
        XCTAssertTrue(preferences.bind(target, to: PinnedFixture.first, in: try Fixture.layout()))
        let raw = try JSONEncoder().encode(PadPreferenceDocument(preferences))
        XCTAssertEqual(try PadPreferenceDocument.decode(raw), preferences)
        let original = String(decoding: raw, as: UTF8.self)
        for (from, to) in [
            (#""bindings":"#, #""rexBindings":[],"bindings":"#),
            (#""bindings":"#, #""rexBindings":"#),
            (#""document":"#, #""document":"other","document":"#),
            (#""action":"#, #""program":"demo","action":"#),
            (#""parameters":"#, #""parameters":{},"parameters":"#),
            ("fixture.note", "rex.focus"), ("fixture.note", "unspecified"),
            ("fixture.note", ".invalid"), ("fixture.note", "invalid..name"),
            ("local:42", "not\\nallowed"), ("local:42", String(repeating: "x", count: 513))
        ] {
            let edited = original.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(edited, original)
            XCTAssertThrowsError(try PadPreferenceDocument.decode(Data(edited.utf8)), from)
        }
    }

    func testOpaqueDocumentIdentifiersRequireIdenticalBytes() throws {
        let id = try XCTUnwrap(ActionID(rawValue: "fixture.note"))
        let original = ActionReference(action: id, parameters: ["id": "caf\u{e9}", "K": "one"])
        let reordered = ActionReference(action: id, parameters: ["K": "one", "id": "caf\u{e9}"])
        let otherValue = ActionReference(action: id, parameters: ["id": "cafe\u{301}", "K": "one"])
        let otherKey = ActionReference(action: id, parameters: ["id": "caf\u{e9}", "\u{212a}": "one"])
        XCTAssertEqual(original, reordered)
        XCTAssertEqual(Set([original, reordered, otherKey, otherValue]).count, 3)
    }

    func testMalformedDestinationCannotReplaceAValidBinding() throws {
        let id = try XCTUnwrap(ActionID(rawValue: "fixture.note"))
        let layout = try Fixture.layout()
        var value = PadPreferences.initial
        XCTAssertTrue(value.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout))
        let original = value
        let large = Dictionary(uniqueKeysWithValues: (1...17).map { ("id\($0)", "demo") })
        for invalid in [["": "empty"], ["id": ""], ["bad\nkey": "any"], large] {
            XCTAssertFalse(value.bind(.init(action: id, parameters: invalid), to: PinnedFixture.first, in: layout))
            XCTAssertEqual(value, original)
        }
    }
}

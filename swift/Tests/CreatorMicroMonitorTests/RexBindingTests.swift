import BeckonActions
import XCTest
import RexFocus
@testable import CreatorMicroMonitor

enum PinnedFixture {
    static let first = PhysicalKey(position: Fixture.first, number: 1)
    static let second = PhysicalKey(position: Fixture.first, number: 2)
    static let otherLayer = PhysicalKey(position: Fixture.second, number: 1)
    static let one = makeTarget("1")
    static let two = makeTarget("2")
    static func makeTarget(_ suffix: String) -> RexTarget {
        RexTarget(hostID: "11111111-aaaa-1111-1111-111111111111",
                  sessionID: "session:22222222-2222-2222-bbbb-222222222222",
                  windowID: "window:33333333-3333-3333-3333-333333333333",
                  blockID: "block:44444444-4444-4444-4444-44444444444\(suffix)", program: "demo")
    }
}

final class RexBindingTests: XCTestCase {
    typealias F = PinnedFixture

    func testSaveReloadOneLayerAndRemoveLeaveOtherLayersAndCapsAlone() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appending(path: "beckon/pad-layout.json"))
        let layout = try Fixture.layout()
        var draft = PadPreferences.initial
        draft.setFollowing(true, layout: layout)
        let original = draft
        XCTAssertTrue(draft.bind(F.one.reference, to: F.otherLayer, in: layout))
        XCTAssertTrue(draft.bind(F.one.reference, to: F.first, in: layout))
        XCTAssertTrue(draft.bind(F.two.reference, to: F.first, in: layout))
        let saved = try store.save(draft, replacing: store.load())
        var copy = try store.load().preferences
        XCTAssertEqual(copy, draft)
        XCTAssertEqual(copy.bindings.map(\.target), [F.two.reference, F.one.reference])
        XCTAssertEqual(copy.binding(for: F.first)?.target, F.two.reference)
        XCTAssertNil(copy.binding(for: F.second))
        XCTAssertEqual(copy.binding(for: F.otherLayer)?.target, F.one.reference)
        copy.remove(try XCTUnwrap(copy.binding(for: F.first)))
        XCTAssertEqual(copy.bindings.map(\.target), [F.one.reference])
        copy.remove(try XCTUnwrap(copy.bindings.first))
        XCTAssertEqual(try store.save(copy, replacing: saved).preferences, original)
        XCTAssertFalse(try String(contentsOf: store.url, encoding: .utf8).contains("rexBindings"))
    }

    func testAmbiguousSignalsAndGeometryFailClosed() throws {
        var draft = PadPreferences()
        let layout = try Fixture.layout()
        XCTAssertFalse(draft.bind(F.one.reference, to: F.first, in: try Fixture.layout(shared: true)))
        XCTAssertFalse(draft.bind(F.one.reference, to: .init(position: Fixture.first, number: 3), in: layout))
        XCTAssertFalse(draft.bind(F.one.reference, to: .init(position: Fixture.second, number: 3), in: layout))
        let pair = try XCTUnwrap(KeyPair(1, 2))
        let layer = try XCTUnwrap(layout[Fixture.first])
        XCTAssertEqual(layer.rehearsalEligibility(for: 3, cap: pair), .invalidKey)
        XCTAssertEqual(layer.rehearsalEligibility(for: 2, cap: pair), .eligible)
        XCTAssertTrue(draft.setWide(pair, enabled: true))
        XCTAssertTrue(draft.bind(F.one.reference, to: F.second, in: layout))
        let pin = try XCTUnwrap(draft.binding(for: F.first))
        XCTAssertEqual(pin.id, F.first)
        XCTAssertEqual(pin.keys, [1, 2])
        XCTAssertTrue(pin.matches(layout))
        XCTAssertFalse(pin.matches(try Fixture.layout(shared: true)))
        XCTAssertTrue(draft.setWide(pair, enabled: false))
        XCTAssertEqual(draft.conflictingBinding, pin)
        XCTAssertThrowsError(try draft.validate())
        XCTAssertFalse(draft.bind(F.two.reference, to: F.second, in: layout))
        draft.remove(pin)
        XCTAssertTrue(draft.bind(F.two.reference, to: F.second, in: layout))
        XCTAssertTrue(draft.setWide(pair, enabled: true))
        XCTAssertThrowsError(try draft.validate())
    }

    func testMalformedAndOverlappingPinsAreRejected() throws {
        var value = PadPreferences()
        XCTAssertTrue(value.bind(F.one.reference, to: F.first, in: try Fixture.layout()))
        let raw = try JSONEncoder().encode(PadPreferenceDocument(value))
        let original = String(decoding: raw, as: UTF8.self)
        XCTAssertEqual(try PadPreferenceDocument.decode(raw), value)
        for (from, to) in [
            ("\"program\":", "\"extra\":0,\"program\":"),
            ("\"program\":", "\"program\":\"x\",\"program\":"),
            ("\"profile\":0", "\"profile\":-1"),
            ("\"keys\":[1]", "\"keys\":[]"),
            ("\"keys\":[1]", "\"keys\":[1,3]"),
            ("\"keys\":[1]", "\"keys\":[99]"),
            (F.one.blockID, "block:short"), (F.one.sessionID, F.one.windowID),
            (F.one.hostID, "missing"), (F.one.program, "bad\\nname")
        ] {
            let edited = original.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(original, edited)
            XCTAssertThrowsError(try PadPreferenceDocument.decode(Data(edited.utf8)), from)
        }
        value.bindings += value.bindings
        XCTAssertThrowsError(try value.validate())
    }
}

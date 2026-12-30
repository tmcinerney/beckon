import BeckonActions
import RexFocus
import XCTest
@testable import CreatorMicroMonitor

final class BindingGestureTests: XCTestCase {
    typealias F = PinnedFixture

    func testLongAndShortPressShareExactBoundaryAndWaitForRelease() {
        let key = F.first
        var recognizer = ReleaseGesture()
        for (gesture, duration, expected): (BindingGesture, Int, ReleaseGesture.Decision?) in [
            (.tap, 499, .run(key)), (.tap, 500, .tooLong),
            (.longPress, 499, .requires(.longPress)), (.longPress, 500, .run(key)),
            (.longPress, 900, .run(key)), (.hold, 900, nil)
        ] {
            XCTAssertNil(recognizer.receive(.down(key), at: 12, busy: false) { _ in gesture })
            XCTAssertEqual(recognizer.receive(.up(key), at: 12 + duration, busy: false) { _ in gesture }, expected)
            XCTAssertNil(recognizer.receive(.up(key), at: 12 + duration, busy: false) { _ in gesture })
        }
    }

    func testDoubleTapUsesReleaseToDownGapAndBothMustBeShort() {
        var recognizer = ReleaseGesture()
        func press(_ down: Int, _ up: Int) -> ReleaseGesture.Decision? {
            XCTAssertNil(recognizer.receive(.down(F.first), at: down, busy: false) { _ in .doubleTap })
            return recognizer.receive(.up(F.first), at: up, busy: false) { _ in .doubleTap }
        }
        XCTAssertEqual(press(0, 499), .requires(.doubleTap))
        XCTAssertEqual(press(748, 1247), .run(F.first))
        XCTAssertEqual(press(1300, 1400), .requires(.doubleTap))
        XCTAssertEqual(press(1650, 1750), .requires(.doubleTap))
        XCTAssertEqual(press(1800, 1900), .run(F.first))
        XCTAssertEqual(press(2000, 2100), .requires(.doubleTap))
        XCTAssertEqual(press(2200, 2700), .requires(.doubleTap))
        XCTAssertEqual(press(2750, 2850), .requires(.doubleTap))
        XCTAssertNil(press(3000, 2999))
        XCTAssertNil(press(.min, .max))
    }

    func testForeignContactsBusyOrInterruptedPressInvalidateThePair() {
        for reason in ["other", "same", "busy", "overlap", "cancel", "unknown", "release", "backwards"] {
            var r = ReleaseGesture()
            func event(_ edge: ContactTransition, _ time: Int, busy: Bool = false,
                       unknown: Bool = false) -> ReleaseGesture.Decision? {
                r.receive(edge, at: time, busy: busy) { _ in unknown ? nil : .doubleTap }
            }
            XCTAssertNil(event(.down(F.first), 10))
            XCTAssertEqual(event(.up(F.first), 40), .requires(.doubleTap))
            switch reason {
            case "other":
                XCTAssertNil(event(.down(F.second), 50))
                XCTAssertEqual(event(.up(F.second), 90), .requires(.doubleTap))
            case "same":
                XCTAssertNil(event(.down(F.first), 50))
                XCTAssertNil(event(.down(F.first), 55))
                XCTAssertNil(event(.up(F.first), 70))
            case "busy": XCTAssertEqual(event(.down(F.first), 50, busy: true), .busy)
            case "overlap": XCTAssertNil(event(.overlap, 50))
            case "cancel": r.cancel()
            case "unknown": XCTAssertNil(event(.down(F.second), 50, unknown: true))
            case "release": XCTAssertNil(event(.up(F.first), 50))
            default:
                XCTAssertNil(event(.down(F.first), 0))
                XCTAssertEqual(event(.up(F.first), 30), .requires(.doubleTap))
                continue
            }
            XCTAssertNil(event(.down(F.first), 100))
            XCTAssertEqual(event(.up(F.first), 120), .requires(.doubleTap), reason)
        }
    }

    @MainActor
    func testActualRoutingIgnoresUnknownContactAndLayerBreakThenRunsOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appending(path: "beckon/pad-layout.json"))
        let rex = RecordingRexClient()
        let monitor = PadMonitor(store: store, providers: [RexActions(rex)]) { _ in NoLayerWritesFeed() }
        defer { monitor.stop() }
        let layout = try Fixture.layout()
        var value = PadPreferences()
        XCTAssertTrue(value.bind(F.one.reference, to: F.first, in: layout))
        XCTAssertTrue(value.bind(F.two.reference, to: F.second, in: layout))
        XCTAssertTrue(value.changeGesture(.doubleTap, for: try XCTUnwrap(value.binding(for: F.first)), in: layout))
        XCTAssertTrue(value.changeGesture(.longPress, for: try XCTUnwrap(value.binding(for: F.second)), in: layout))
        _ = try store.save(value, replacing: store.load())
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(layout)))
        monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        let review = try await monitor.prepareBindings()
        XCTAssertEqual(review.rows.map(\.pin.gesture), [.doubleTap, .longPress])
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
        func press(_ key: Int, at time: Int, duration: Int = 40) async {
            let id = "SA_\(key)"
            monitor.receive(.activity(1, .edge(route: id, down: true), time, .ready, true))
            monitor.receive(.activity(1, .edge(route: id, down: false), time + duration, .ready, false))
            await monitor.bindings.job?.value
        }
        await press(1, at: 10)
        await press(90, at: 60)
        await press(1, at: 110)
        monitor.receive(.activity(1, .layer(Fixture.second), 160, .ready, false))
        monitor.receive(.activity(1, .layer(Fixture.first), 170, .ready, false))
        await press(1, at: 180)
        XCTAssertTrue(rex.requests.isEmpty)
        await press(1, at: 240)
        await press(2, at: 320, duration: 499)
        XCTAssertEqual(rex.requests, [F.one])
        await press(2, at: 900, duration: 505)
        XCTAssertEqual(rex.requests, [F.one, F.two])

        // A lost up followed by a second down must not complete a gesture.
        await press(1, at: 1500)
        monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 1600, .ready, true))
        await press(1, at: 1630)
        monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 1800, .ready, true))
        await press(2, at: 2410)
        XCTAssertEqual(rex.requests, [F.one, F.two])
    }

    @MainActor
    func testGestureSurvivesCopyAndPortableRemapButNeverChangesAHold() async throws {
        let layout = try Fixture.layout()
        var prefs = PadPreferences()
        let catalog = try await ActionLibrary([RexActions(RecordingRexClient())]).discover()
        let choice = try XCTUnwrap(catalog.groups.first?.options.first)
        XCTAssertTrue(prefs.bind(choice, to: F.first, in: layout))
        let tap = try XCTUnwrap(prefs.binding(for: F.first))
        XCTAssertFalse(prefs.changeGesture(.hold, for: tap, in: layout))
        XCTAssertTrue(prefs.changeGesture(.doubleTap, for: tap, in: layout))
        XCTAssertFalse(prefs.changeGesture(.longPress, for: tap, in: layout))
        XCTAssertTrue(prefs.bind(choice, to: F.otherLayer, in: layout))
        let portable = try LayerDraft(exporting: Fixture.first, from: prefs)
        XCTAssertEqual(portable.entries.map(\.gesture), [.doubleTap])
        let copy = LayerBindingCopy(source: Fixture.first, destination: Fixture.second, layout: layout,
                                    preferences: prefs, groups: catalog.groups)
        XCTAssertNil(copy.applying([F.first], replaceExisting: false, layout: layout, to: prefs))
        let next = try XCTUnwrap(copy.applying([F.first], replaceExisting: true, layout: layout, to: prefs))
        XCTAssertEqual(next.binding(for: F.otherLayer)?.gesture, .doubleTap)
        XCTAssertTrue(portable.remap(key: 1, to: choice, on: Fixture.second, in: layout, editing: &prefs))
        XCTAssertEqual(next, prefs)
        let short = ActionChoice(id: choice.id, detail: "", state: "", help: "", trigger: .hold)
        XCTAssertFalse(prefs.bind(short, to: F.first, in: layout, gesture: .doubleTap))
        XCTAssertTrue(prefs.bind(short, to: F.first, in: layout))
        let held = try XCTUnwrap(prefs.binding(for: F.first))
        XCTAssertEqual(held.gesture, .hold)
        XCTAssertFalse(prefs.changeGesture(.longPress, for: held, in: layout))
    }

    func testNewGesturesCannotBeReadAsOrdinaryLegacyTaps() throws {
        let layout = try Fixture.layout()
        var prefs = PadPreferences()
        XCTAssertTrue(prefs.bind(F.one.reference, to: F.first, in: layout))
        let encoder = JSONEncoder()
        let tap = try encoder.encode(PadPreferenceDocument(prefs))
        XCTAssertTrue(String(decoding: tap, as: UTF8.self).contains("rexBindings"))
        let pad = try XCTUnwrap(PadFingerprint(product: 1, serial: "fixture"))
        let before = LocalApproval(pad: pad, profile: 0, layout: layout, preferences: prefs)
        let first = try XCTUnwrap(prefs.binding(for: F.first))
        XCTAssertTrue(prefs.changeGesture(.longPress, for: first, in: layout))
        XCTAssertNotEqual(before, LocalApproval(pad: pad, profile: 0, layout: layout, preferences: prefs))
        let changed = try encoder.encode(PadPreferenceDocument(prefs))
        XCTAssertEqual(try PadPreferenceDocument.decode(changed), prefs)
        let json = String(decoding: changed, as: UTF8.self)
        XCTAssertTrue(json.contains(#""trigger":"longPress""#))
        for invalid in [json.replacingOccurrences(of: #""bindings""#, with: #""rexBindings""#),
                        json.replacingOccurrences(of: "longPress", with: "sticky"),
                        json.replacingOccurrences(of: #""trigger":"longPress""#, with: #""trigger":"tap","trigger":"longPress""#)] {
            XCTAssertThrowsError(try PadPreferenceDocument.decode(Data(invalid.utf8)))
        }
    }
}

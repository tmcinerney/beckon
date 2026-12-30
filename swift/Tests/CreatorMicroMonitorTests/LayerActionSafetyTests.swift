import RexFocus
import BeckonActions
import Foundation
import XCTest

@testable import CreatorMicroMonitor

@MainActor
final class LayerActionSafetyTests: XCTestCase {
    // Real device decoding and request encoding with a recording transport.
    // Both app activation and Rex are simulated. All writes stay in the fixture.
    private let fixtureApp = FocusIdentity(bundleID: "test.editor", path: nil, pid: 901)
    private let initial = FocusIdentity(bundleID: "example.test.window", path: nil, pid: 902)
    private var foreground: FocusIdentity?
    private var attempts = 0
    private let rex = RecordingRexClient()
    private var pending: CheckedContinuation<Void, Never>?
    private var pendingSensor: CheckedContinuation<Void, Never>?
    private var delayFocus = false
    private var holdSensor = false
    private let third = LayerPosition(profile: 0, layer: 3)

    private func makeMonitor(_ f: DeviceFixture, _ feed: RecordingPadFeed,
                             linkedLayer: Int = 2) async throws -> PadMonitor {
        let keys = [
            ["SA_1", "SA_2"], ["SA_2", "KC_NONE", "KC_NONE", "KC_NONE"], Array(repeating: "KC_NONE", count: 4),
            Array(repeating: "KC_NONE", count: 3),
        ]
        let blank: [String: Any] = ["name": "Home", "layout": ["keymap": keys]]
        let zone: [String: Any] = [
            "effect": "solid", "speed": 0.5, "magic": 0.9, "brightness": 0.75, "color": 98765,
        ]
        let linked: [String: Any] = [
            "name": "Editor", "linkedAppId": 1, "layout": ["keymap": keys],
            "lights": ["backlight": zone, "underglow": zone],
        ]
        var saved = Array(repeating: blank, count: max(3, linkedLayer))
        saved[linkedLayer - 1] = linked
        let json: [String: Any] = [
            "linkedApps": [["id": 1, "process": "test.editor", "name": "Editor"]],
            "profiles": [["name": "Main", "layers": saved]],
        ]
        let data = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        try data.write(to: f.cache.appendingPathComponent("keymap.json"))
        let layout = try InputLayout(keymap: data, actions: Fixture.actions)
        let store = PadPreferenceStore(url: f.root.appendingPathComponent("local/layout.json"))
        var prefs = PadPreferences.initial
        prefs.setFocusing(true, layout: layout)
        prefs.setFollowing(true, layout: layout)
        prefs.setGlow(.dim, for: .bluetooth, layout: layout)
        XCTAssertTrue(prefs.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout))
        _ = try store.save(prefs, replacing: store.load())
        foreground = initial
        let workspace = LayerAppWorkspace(
            frontmost: { self.foreground },
            running: { _ in [self.fixtureApp] },
            activate: { app in
                self.attempts += 1
                if self.delayFocus { await withCheckedContinuation { self.pending = $0 } }
                self.foreground = app
                return true
            }, settle: { _ in if self.holdSensor { await withCheckedContinuation { self.pendingSensor = $0 } } },
            poll: {})
        feed.verifyAction = { focus in
            guard let check = f.session.prepareAction(focus) else { return false }
            return f.session.permitsAction(focus, check: check, revision: check.readRevision())
        }
        let m = PadMonitor(store: store, ownBundleID: initial.bundleID, providers: [RexActions(rex)], appWorkspace: workspace) {
            feed.emit = $0
            return feed
        }
        await m.loadPreferences()
        m.start()
        try f.ready()
        deliver(f, m)
        XCTAssertEqual(m.session.active, Fixture.first)
        XCTAssertTrue(m.confirmMapping(try XCTUnwrap(m.mappingReview)))
        XCTAssertTrue(m.following)
        return m
    }

    private func deliver(_ f: DeviceFixture, _ m: PadMonitor) {
        let messages = f.messages
        f.messages.removeAll()
        for message in messages { m.receive(message) }
    }

    private func select(_ n: Int, _ f: DeviceFixture, _ m: PadMonitor) {
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":\#(n)}}"#)
        deliver(f, m)
        XCTAssertEqual(m.session.active?.layer, n)
    }

    func testUnsupportedSavedLayerCannotFocusFollowOrSendLighting() async throws {
        let fixture = try DeviceFixture()
        let feed = RecordingPadFeed()
        let outside = KeypadGeometry.liveLayers.upperBound + 1
        let monitor = try await makeMonitor(fixture, feed, linkedLayer: outside)
        defer { monitor.stop() }
        let saved = LayerPosition(profile: 0, layer: outside)
        XCTAssertNotNil(monitor.session.layout?[saved])
        await monitor.focused(fixtureApp)?.value
        XCTAssertTrue(feed.selections.isEmpty)

        fixture.receive(#"{"m":"kb.pl","p":{"p":0,"l":\#(outside)}}"#)
        deliver(fixture, monitor)
        await monitor.appFocusJob?.value
        await monitor.glowJob?.value
        XCTAssertNotEqual(monitor.session.active, saved)
        XCTAssertEqual(fixture.driver.writes.count, 2, "Initial status and a single recovery query")
        try fixture.reply(layer: outside) // Also verifies that the last command was device.status.
        deliver(fixture, monitor)
        XCTAssertFalse(monitor.layerActionsReady)
        XCTAssertTrue(feed.previews.isEmpty)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(fixture.driver.writes.count, 2)
        monitor.browse(saved)
        XCTAssertEqual(monitor.displayedPosition, saved)
    }

    func testBindingRechecksDeviceBetweenReleaseAndDispatch() async throws {
        enum Change: CaseIterable { case competingOwner, replacedLayout, disconnect, differentLayer }
        for change in Change.allCases {
            let f = try DeviceFixture()
            let feed = RecordingPadFeed()
            let monitor = try await makeMonitor(f, feed)
            defer { monitor.stop() }
            let enabled = try await monitor.enableBindings(monitor.prepareBindings())
            XCTAssertTrue(enabled)
            f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":1}}"#, time: 10)
            f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":0}}"#, time: 149)
            deliver(f, monitor)
            XCTAssertNotNil(monitor.bindings.job)
            // Hold the newer callback off the main actor until after dispatch.
            switch change {
            case .competingOwner: f.otherController = true
            case .replacedLayout:
                try Fixture.keymap().write(to: f.cache.appending(path: "keymap.json"), options: .atomic)
            case .disconnect: f.driver.input?(.removed(1))
            case .differentLayer: f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
            }
            await monitor.bindings.job?.value
            XCTAssertTrue(rex.requests.isEmpty, "\(change)")
            rex.requests.removeAll()
            deliver(f, monitor)
        }
    }

    func testPositiveControlWithFreshMapAndNoOverlap() async throws {
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        let review = try await m.prepareBindings()
        let enabled = await m.enableBindings(review)
        XCTAssertTrue(enabled)
        for (act, time) in [(1, 10), (0, 149)] {
            f.receive(#"{"m":"kb.sa","p":{"sa":1,"act":\#(act)}}"#, time: time)
            deliver(f, m)
        }
        await m.bindings.job?.value
        XCTAssertEqual(rex.requests, [PinnedFixture.one])
        select(2, f, m)
        await m.appFocusJob?.value
        await m.glowJob?.value
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(feed.previews.count, 1)
        XCTAssertEqual(foreground, fixtureApp)
        XCTAssertTrue(feed.selections.isEmpty)
    }

    func testAnAmbiguousSecondRouteCancelsThePinnedTap() async throws {
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        let review = try await m.prepareBindings()
        let ok = await m.enableBindings(review)
        XCTAssertTrue(ok)
        XCTAssertNil(m.session.layout?[Fixture.first]?.key(for: "SA_2"))
        for (sa, act, time) in [(1, 1, 10), (2, 1, 25), (2, 0, 67), (1, 0, 156)] {
            f.receive(#"{"m":"kb.sa","p":{"sa":\#(sa),"act":\#(act)}}"#, time: time)
            deliver(f, m)
        }
        await m.bindings.job?.value
        XCTAssertTrue(rex.requests.isEmpty, "A distinct, ambiguous contact must cancel the outstanding tap")
    }

    func testStepIntentIsConfirmedAsAStepByTheDevice() async throws {
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        m.stepLayer(Fixture.second)
        let step = try XCTUnwrap(feed.selections.last)
        f.session.select(step)
        let check = try f.check()
        f.session.finish(check, revision: check.readRevision())
        deliver(f, m)
        XCTAssertEqual(m.session.control, .changing(Fixture.second, origin: .step))
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":2}}"#)
        guard case .activity(_, .layer(Fixture.second)?, _, .ready, _, .step)? = f.messages.last else {
            return XCTFail("A confirmed step must carry its origin")
        }
        deliver(f, m)
        await m.appFocusJob?.value
        XCTAssertEqual(attempts, 1)
    }

    func testNextPhysicalChangeAfterPickerRejectionStillTriggersLayerActions() async throws {
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        f.select()
        let c = try f.check()
        f.session.finish(c, revision: c.readRevision())
        deliver(f, m)
        guard case .changing = m.session.control else { return XCTFail("Expected changing") }
        let frame = try XCTUnwrap(Report.Frame(report: try XCTUnwrap(f.driver.writes.last)))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(frame.payload)) as? [String: Any])
        let id = try XCTUnwrap(obj["id"] as? Int)
        f.receive(#"{"id":\#(id),"error":{"code":400}}"#)
        deliver(f, m)
        XCTAssertEqual(m.session.control, .rejected)
        select(2, f, m)
        XCTAssertEqual(m.session.control, .ready)
        await m.appFocusJob?.value
        await m.glowJob?.value
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(feed.previews.count, 1)
    }

    func testDelayedActivationCannotUndoNewerPhysicalLayer() async throws {
        // Hold the fake macOS completion past the user's next physical layer change.
        delayFocus = true
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        select(2, f, m)
        let original = try XCTUnwrap(m.appFocusJob)
        for _ in 0..<500 where pending == nil { try await Task.sleep(for: .milliseconds(2)) }
        let gate = try XCTUnwrap(pending)
        pending = nil
        select(3, f, m)
        gate.resume()
        await original.value
        XCTAssertEqual(m.session.active, third)
        XCTAssertEqual(foreground, fixtureApp)
        await m.focused(fixtureApp)?.value
        let before = f.driver.writes.count
        if let late = feed.selections.first {
            f.session.select(late)
            let check = try f.check()
            f.session.finish(check, revision: check.readRevision())
        }
        let sent = try f.driver.writes.dropFirst(before).map { bytes -> String in
            let frame = try XCTUnwrap(Report.Frame(report: bytes))
            return String(decoding: frame.payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        XCTAssertTrue(sent.isEmpty, "A late activation must not undo the new layer")
    }

    func testEchoBeforeWorkspaceCompletionIsConsumedOnlyOnce() async throws {
        delayFocus = true
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        select(2, f, m)
        let submitted = try XCTUnwrap(m.appFocusJob)
        for _ in 0..<500 where pending == nil { try await Task.sleep(for: .milliseconds(2)) }
        let gate = try XCTUnwrap(pending)
        pending = nil
        select(3, f, m)
        foreground = fixtureApp
        await m.focused(fixtureApp)?.value
        XCTAssertTrue(feed.selections.isEmpty)
        gate.resume()
        await submitted.value
        XCTAssertNil(m.appFocusResult)
        await m.focused(initial)?.value
        await m.focused(fixtureApp)?.value
        XCTAssertEqual(feed.selections.map(\.position), [Fixture.second])
    }

    func testRecoveryReadbackDoesNotTriggerLightingOrActivation() async throws {
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        f.receive(#"{"m":"kb.pl","p":{"p":0,"l":"bad"}}"#)
        try f.reply(layer: 2)
        deliver(f, m)
        XCTAssertEqual(m.session.active, Fixture.second)
        XCTAssertNil(m.glowJob)
        XCTAssertNil(m.appFocusJob)
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(feed.previews.isEmpty)
    }

    func testChangedInputCachePreventsActivationDuringSensorDelay() async throws {
        try await invalidateWhileSettling(false)
    }

    func testNewControllerPreventsActivationDuringSensorDelay() async throws {
        try await invalidateWhileSettling(true)
    }

    private func invalidateWhileSettling(_ controller: Bool) async throws {
        // Hold the sensor settle step before the next environment check.
        holdSensor = true
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        select(2, f, m)
        let pendingWork = try XCTUnwrap(m.appFocusJob)
        for _ in 0..<500 where pendingSensor == nil { try await Task.sleep(for: .milliseconds(2)) }
        let gate = try XCTUnwrap(pendingSensor)
        pendingSensor = nil
        if controller {
            f.otherController = true
        } else {
            try Fixture.keymap().write(to: f.cache.appendingPathComponent("keymap.json"), options: .atomic)
        }
        gate.resume()
        await pendingWork.value
        if controller {
            XCTAssertFalse(f.lifetime.active, "The admission check must retire the competing device")
        } else {
            guard case .activity(_, _, _, .layoutChanged, _, _)? = f.messages.last else {
                return XCTFail("Expected the admission check to invalidate the stale map")
            }
        }
        XCTAssertFalse(f.session.checkEnvironment())
        XCTAssertEqual(attempts, 0, "Do not request focus after a layout change or loss of ownership")
    }
}

extension LayerActionSafetyTests {
    func testCyclingBackToPendingAppSharesOneRequestAndConsumesOnlyOneEcho() async throws {
        delayFocus = true
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        select(2, f, m)
        let first = try XCTUnwrap(m.appFocusJob)
        for _ in 0..<500 where pending == nil { try await Task.sleep(for: .milliseconds(2)) }
        let gate = try XCTUnwrap(pending)
        pending = nil
        delayFocus = false
        select(3, f, m)
        select(2, f, m)
        await m.appFocusJob?.value
        XCTAssertEqual(attempts, 1, "The original request is still pending")
        select(3, f, m)
        gate.resume()
        await first.value
        await m.focused(fixtureApp)?.value
        XCTAssertTrue(feed.selections.isEmpty)
        foreground = initial
        await m.focused(initial)?.value
        foreground = fixtureApp
        await m.focused(fixtureApp)?.value
        XCTAssertEqual(feed.selections.map(\.position), [Fixture.second])
    }

    func testMatchingEchoAllowsAnotherImmediatePhysicalActivation() async throws {
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        for count in 1...2 {
            select(2, f, m)
            await m.focused(initial)?.value // A duplicate foreground observation changes nothing.
            await m.appFocusJob?.value
            XCTAssertEqual(attempts, count)
            XCTAssertEqual(foreground, fixtureApp)
            await m.focused(fixtureApp)?.value
            select(3, f, m)
            foreground = initial
            await m.focused(initial)?.value
        }
        XCTAssertTrue(feed.selections.isEmpty)
    }

    func testReturningToOriginalForegroundDoesNotRevivePendingSensorFocus() async throws {
        holdSensor = true
        let f = try DeviceFixture()
        let feed = RecordingPadFeed()
        let m = try await makeMonitor(f, feed)
        defer { m.stop() }
        select(2, f, m)
        let job = try XCTUnwrap(m.appFocusJob)
        for _ in 0..<500 where pendingSensor == nil { try await Task.sleep(for: .milliseconds(2)) }
        let gate = try XCTUnwrap(pendingSensor)
        pendingSensor = nil
        let unrelated = FocusIdentity(bundleID: "example.other", path: nil, pid: 903)
        foreground = unrelated
        await m.focused(unrelated)?.value
        foreground = initial
        await m.focused(initial)?.value
        gate.resume()
        await job.value
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(foreground, initial)
        await m.glowJob?.value
        XCTAssertEqual(feed.previews.map(\.position), [Fixture.second])
    }
}

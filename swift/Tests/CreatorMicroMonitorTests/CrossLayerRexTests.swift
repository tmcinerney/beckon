import BeckonActions
import RexFocus
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class CrossLayerRexTests: XCTestCase {
    private let rexLayer = Fixture.first
    private let orcaLayer = Fixture.second
    private let rexApp = FocusIdentity(bundleID: "com.superlogical.rex", path: nil, pid: 123)
    private let orcaApp = FocusIdentity(bundleID: "com.stablyai.orca", path: nil, pid: 456)

    func testDuplicateRexPinUsesOnlyTheActiveLayerAndRunsOnce() async throws {
        try await run { monitor, feed, rex, _ in
            let rexKey = PhysicalKey(position: rexLayer, number: 1)
            let orcaKey = PhysicalKey(position: orcaLayer, number: 2)
            let green = KeyLightingAppearance.solid(color: 0x20c873, brightness: 0.45)
            try await wait { monitor.feedback.indicators == [rexKey: .agent(.init(phase: .done, focused: false))] }
            XCTAssertEqual(rex.reads, [[PinnedFixture.one.reference]])
            let previous = try XCTUnwrap(feed.lights.last)
            XCTAssertEqual(previous.position, rexLayer)
            XCTAssertEqual(previous.keys, [1])
            XCTAssertEqual(previous.appearance, green)

            layer(orcaLayer, on: monitor, at: 100)
            XCTAssertTrue(monitor.feedback.indicators.isEmpty)
            XCTAssertFalse(previous.intent.current)
            XCTAssertEqual(feed.clears, [1])
            try await wait { monitor.feedback.indicators == [orcaKey: .agent(.init(phase: .done, focused: false))] }
            XCTAssertEqual(rex.reads, [[PinnedFixture.one.reference], [PinnedFixture.one.reference]])
            XCTAssertEqual(feed.lights.last?.position, orcaLayer)
            XCTAssertEqual(feed.lights.last?.keys, [2])
            XCTAssertEqual(feed.lights.last?.appearance, green)
            XCTAssertTrue(rex.client.requests.isEmpty)

            // The two layers share Smart Action routes but use different key coordinates.
            // SA_2 occurs on the unbound first key on this layer.
            await tap("SA_2", on: monitor, at: 200)
            XCTAssertTrue(rex.client.requests.isEmpty)
            await tap("SA_1", on: monitor, at: 400)
            XCTAssertEqual(rex.client.requests, [PinnedFixture.one])
            XCTAssertEqual(monitor.outcomes.counts.foreground, 1)
            try await wait { monitor.feedback.indicators == [orcaKey: .agent(.init(phase: .done, focused: true))] }
            XCTAssertEqual(feed.lights.last?.position, orcaLayer)
            XCTAssertEqual(feed.lights.last?.keys, [2])
            XCTAssertEqual(feed.lights.last?.appearance, .solid(color: KeyIndicator.focusColor, brightness: 0.95))
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    func testLateStatusCannotRepaintTheSamePinOnAnotherLayer() async throws {
        let rex = CrossLayerRex()
        rex.deferFirstSample = true
        try await run(rex: rex) { monitor, feed, rex, _ in
            try await wait { rex.delayedSample != nil }
            layer(orcaLayer, on: monitor, at: 100)
            XCTAssertTrue(monitor.feedback.indicators.isEmpty)
            let orcaKey = PhysicalKey(position: orcaLayer, number: 2)
            try await wait { monitor.feedback.indicators[orcaKey] == .agent(.init(phase: .done, focused: false)) }
            rex.finishDelayedSample()
            try await wait { rex.delayedSampleReturned }
            // Send an ordinary input to also re-evaluate feedback with the late reply retired.
            await tap("SA_2", on: monitor, at: 200)
            XCTAssertEqual(monitor.feedback.indicators, [orcaKey: .agent(.init(phase: .done, focused: false))])
            XCTAssertEqual(feed.lights.map(\.position), [orcaLayer])
            XCTAssertEqual(feed.lights.map(\.appearance), [.solid(color: 0x20c873, brightness: 0.45)])
            XCTAssertTrue(rex.client.requests.isEmpty)
        }
    }

    func testBidirectionalLinksFollowRexAfterPressAndDoNotReactivateIt() async throws {
        try await run(linking: true) { monitor, feed, rex, mac in
            mac.frontmost = rexApp
            layer(orcaLayer, on: monitor, at: 100, source: .sensor)
            let activate = try XCTUnwrap(monitor.appFocusJob)
            await activate.value
            XCTAssertEqual(mac.activations, [orcaApp])
            XCTAssertNil(monitor.focused(orcaApp), "The layer's own app activation is consumed")

            var following: Task<Void, Never>?
            rex.client.duringFocus = {
                mac.frontmost = self.rexApp
                following = monitor.focused(self.rexApp)
                XCTAssertNotNil(following)
                await Task.yield()
                XCTAssertTrue(feed.selections.isEmpty, "Wait for the Rex tap to finish verification")
            }
            await tap("SA_1", on: monitor, at: 200)
            await following?.value
            rex.client.duringFocus = nil
            XCTAssertEqual(rex.client.requests, [PinnedFixture.one])
            XCTAssertEqual(monitor.outcomes.counts.foreground, 1)
            let selection = try XCTUnwrap(feed.selections.first)
            XCTAssertEqual(feed.selections.count, 1)
            XCTAssertEqual(selection.from, orcaLayer)
            XCTAssertEqual(selection.position, rexLayer)
            layer(selection.position, on: monitor, at: 400, source: .application)
            XCTAssertNil(monitor.appFocusJob)
            XCTAssertEqual(mac.activations, [orcaApp], "An app-driven layer change does not activate its app")
            let rexKey = PhysicalKey(position: rexLayer, number: 1)
            try await wait { monitor.feedback.indicators == [rexKey: .agent(.init(phase: .done, focused: true))] }
            XCTAssertEqual(feed.lights.last?.position, rexLayer)
            XCTAssertEqual(feed.lights.last?.keys, [1])
            XCTAssertEqual(feed.lights.last?.appearance, .solid(color: KeyIndicator.focusColor, brightness: 0.95))
        }
    }

    func testRexSelectedInBackgroundKeepsTheOrcaLayerAndUpdatesItsLight() async throws {
        try await run(linking: true) { monitor, feed, rex, mac in
            rex.client.selection = .inBackground
            layer(orcaLayer, on: monitor, at: 100)
            await tap("SA_1", on: monitor, at: 200)
            XCTAssertEqual(rex.client.requests, [PinnedFixture.one])
            XCTAssertEqual(monitor.outcomes.counts.background, 1)
            XCTAssertEqual(mac.frontmost, orcaApp)
            XCTAssertEqual(monitor.session.active, orcaLayer)
            XCTAssertTrue(feed.selections.isEmpty)
            let key = PhysicalKey(position: orcaLayer, number: 2)
            try await wait { monitor.feedback.indicators == [key: .agent(.init(phase: .done, focused: true))] }
            XCTAssertEqual(feed.lights.last?.position, orcaLayer)
            XCTAssertEqual(feed.lights.last?.appearance, .solid(color: KeyIndicator.focusColor, brightness: 0.95))
        }
    }

    func testSharedRouteCannotBePinnedOnOrcaLayer() throws {
        let map = try layout(ambiguousOrca: true)
        var prefs = PadPreferences()
        let target = PinnedFixture.one.reference
        XCTAssertTrue(prefs.bind(target, to: PhysicalKey(position: rexLayer, number: 1), in: map))
        for number in [1, 2] {
            XCTAssertFalse(prefs.bind(target, to: PhysicalKey(position: orcaLayer, number: number), in: map))
        }
        XCTAssertEqual(prefs.bindings.map(\.id.position), [rexLayer])
    }

    private func layout(ambiguousOrca: Bool = false) throws -> InputLayout {
        let links: [[String: Any]] = [
            ["id": 10, "name": "Rex", "process": rexApp.bundleID],
            ["id": 11, "name": "Orca", "process": orcaApp.bundleID],
        ]
        func layer(_ keys: [String], id: Int, name: String) -> [String: Any] {
            ["name": name, "linkedAppId": id, "layout": ["keymap": [
                keys, Array(repeating: "-", count: 4), Array(repeating: "-", count: 4),
                Array(repeating: "-", count: 3),
            ]]]
        }
        let layers = [layer(["SA_1", "SA_2"], id: 10, name: "Rex"),
                      layer([ambiguousOrca ? "SA_1" : "SA_2", "SA_1"], id: 11, name: "Orca")]
        let keymap = try JSONSerialization.data(withJSONObject: ["linkedApps": links, "profiles": [["layers": layers]]])
        return try InputLayout(keymap: keymap, actions: Fixture.actions)
    }

    private func run(rex: CrossLayerRex = CrossLayerRex(), linking: Bool = false,
                     _ test: (PadMonitor, CrossLayerPad, CrossLayerRex, CrossLayerWorkspace) async throws -> Void)
        async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = PadPreferenceStore(url: root.appending(path: "layout.json"))
        let feed = CrossLayerPad()
        let mac = CrossLayerWorkspace(rex: rexApp, orca: orcaApp)
        let monitor = PadMonitor(store: store, providers: [RexActions(rex)], appWorkspace: mac.adapter) { _ in feed }
        defer {
            rex.finishDelayedSample()
            monitor.stop()
            try? FileManager.default.removeItem(at: root)
        }
        let map = try layout()
        var prefs = PadPreferences()
        for key in [PhysicalKey(position: rexLayer, number: 1), PhysicalKey(position: orcaLayer, number: 2)] {
            XCTAssertTrue(prefs.bind(PinnedFixture.one.reference, to: key, in: map))
        }
        prefs.setKeyLighting(.agents, for: .usb, layout: map)
        prefs.setFollowing(linking, layout: map)
        prefs.setFocusing(linking, layout: map)
        _ = try store.save(prefs, replacing: store.load())
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .usb, .success(map)))
        layer(rexLayer, on: monitor, at: 0)
        let approval = try await monitor.prepareBindings()
        XCTAssertEqual(approval.count, 2)
        let enabled = await monitor.enableBindings(approval, includeLayerSettings: true)
        XCTAssertTrue(enabled)
        try await test(monitor, feed, rex, mac)
    }

    private func layer(_ position: LayerPosition, on monitor: PadMonitor, at time: Int,
                       source: ConfirmedLayerChange.Source? = nil) {
        monitor.receive(.activity(1, .layer(position), time, .ready, false, source: source))
    }

    private func tap(_ route: String, on monitor: PadMonitor, at time: Int) async {
        monitor.receive(.activity(1, .edge(route: route, down: true), time, .ready, true))
        monitor.receive(.activity(1, .edge(route: route, down: false), time + 60, .ready, false))
        await monitor.bindings.job?.value
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line, for ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for Rex key feedback", file: file, line: line)
                throw Timeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private struct Timeout: Error {}
}

private final class CrossLayerPad: PadFeed {
    private(set) var lights: [KeyLightingSelection] = []
    private(set) var clears: [UInt64] = []
    private(set) var selections: [LayerSelection] = []

    @MainActor
    func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        await consent()
    }

    func setKeyLighting(_ request: KeyLightingSelection) { lights.append(request) }
    func clearKeyLighting(connection: UInt64) { clears.append(connection) }
    func select(_ request: LayerSelection) { selections.append(request) }
}

@MainActor
private final class CrossLayerRex: RexActivityReading {
    let client = RecordingRexClient()
    private var selected: RexTarget?
    private(set) var reads: [Set<ActionReference>] = []
    var deferFirstSample = false
    private(set) var delayedSample: CheckedContinuation<Void, Never>?
    private(set) var delayedSampleReturned = false

    func discover() async throws -> RexCatalog { try await client.discover() }

    func focus(_ target: RexTarget, in verified: RexClient) async throws -> RexSelection {
        let outcome = try await client.focus(target, in: verified)
        selected = target
        return outcome
    }

    func activitySource(for verified: RexClient) throws -> ActionActivitySource {
        XCTAssertEqual(verified, client.client)
        return ActionActivitySource { [self] references in
            reads.append(references)
            if deferFirstSample && reads.count == 1 {
                await withCheckedContinuation { delayedSample = $0 }
                delayedSampleReturned = true
                return [PinnedFixture.one.reference: .init(phase: .failed, focused: false)]
            }
            return [PinnedFixture.one.reference: .init(phase: .done, focused: selected == PinnedFixture.one)]
        }
    }

    func finishDelayedSample() {
        delayedSample?.resume()
        delayedSample = nil
    }
}

@MainActor
private final class CrossLayerWorkspace {
    var frontmost: FocusIdentity
    private let apps: [FocusIdentity]
    private(set) var activations: [FocusIdentity] = []

    init(rex: FocusIdentity, orca: FocusIdentity) {
        frontmost = orca
        apps = [rex, orca]
    }

    var adapter: LayerAppWorkspace {
        LayerAppWorkspace(frontmost: { self.frontmost }, running: { bundle in
            self.apps.filter { $0.bundleID == bundle }
        }, activate: { app in
            self.activations.append(app)
            self.frontmost = app
            return true
        }, settle: { _ in })
    }
}

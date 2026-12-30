import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class RehearsalIntegrationTests: XCTestCase {
    @MainActor
    func testJoinedReportsClassifyOneHoldAndOneDoubleTap() async throws {
        try await withMonitor { monitor, feed in
            let canonical = self.key(1)
            monitor.test(self.key(2))
            XCTAssertEqual(monitor.testKey, canonical)

            self.edge("SA_2", true, at: 10, to: monitor)
            self.edge("SA_2", true, at: 10, to: monitor)
            self.edge("SA_1", true, at: 20, to: monitor)
            self.edge("SA_2", false, at: 30, stillHeld: true, to: monitor)
            self.edge("SA_2", false, at: 30, stillHeld: true, to: monitor)
            XCTAssertEqual(monitor.rehearsal.state, .pressed)
            XCTAssertEqual(monitor.rehearsal.deadline, 310)
            XCTAssertEqual(monitor.session.completed, 0)
            XCTAssertTrue(monitor.session.isDown(canonical))

            self.edge("SA_1", false, at: 360, to: monitor)
            XCTAssertEqual(monitor.rehearsal.state, .idle)
            XCTAssertEqual(monitor.rehearsal.holds, 1)
            XCTAssertEqual(monitor.session.history.first?.duration, 350)

            self.edge("SA_2", true, at: 400, to: monitor)
            self.edge("SA_2", false, at: 410, to: monitor)
            self.edge("SA_1", true, at: 420, to: monitor)
            self.edge("SA_1", false, at: 440, to: monitor)
            XCTAssertEqual(monitor.rehearsal.doubleTaps, 1)
            XCTAssertEqual(monitor.rehearsal.taps, 0)
            XCTAssertEqual(monitor.rehearsal.holds, 1)
            XCTAssertEqual(monitor.rehearsal.cancelled, 0)
            XCTAssertNil(monitor.rehearsal.deadline)
            XCTAssertEqual(monitor.session.counts, [canonical: 3])
            XCTAssertEqual(monitor.session.rawEdges, 10)
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    @MainActor
    func testSelectionIsBlockedWhileTestingAndAnExistingRequestIsCancelled() async throws {
        try await withMonitor { monitor, feed in
            monitor.selectLayer(Fixture.second)
            let first = try XCTUnwrap(feed.selections.first)
            XCTAssertEqual(first.position, Fixture.second)
            XCTAssertEqual(first.from, Fixture.first)
            XCTAssertEqual(first.connection, 1)
            XCTAssertTrue(first.intent.valid(foreground: nil))

            monitor.test(self.key(1))
            XCTAssertFalse(first.intent.valid(foreground: nil))
            monitor.selectLayer(Fixture.second)
            XCTAssertEqual(feed.selections.count, 1)

            monitor.stopTesting()
            monitor.selectLayer(Fixture.second)
            XCTAssertEqual(feed.selections.count, 2)
            let second = try XCTUnwrap(feed.selections.last)
            XCTAssertTrue(second.intent.valid(foreground: nil))
        }
    }

    @MainActor
    func testCannotPickWhileHeldOrRehearseInvalidAndAmbiguousKeys() async throws {
        try await withMonitor { monitor, feed in
            self.edge("SA_1", true, at: 10, to: monitor)
            XCTAssertTrue(monitor.session.keyHeld)
            XCTAssertFalse(monitor.canTest(self.key(2)))
            monitor.test(self.key(2))
            XCTAssertNil(monitor.testKey)
            XCTAssertEqual(monitor.rehearsal.state, .idle)
            self.edge("SA_1", false, at: 20, to: monitor)
            XCTAssertTrue(monitor.canTest(self.key(2)))

            for invalid in [self.key(Int.min), self.key(0), self.key(14), self.key(Int.max), self.key(3),
                            self.key(1, on: Fixture.second)] {
                XCTAssertFalse(monitor.canTest(invalid))
                monitor.test(invalid)
                XCTAssertNil(monitor.testKey)
            }
            self.layer(Fixture.second, at: 30, to: monitor)
            XCTAssertFalse(monitor.canTest(self.key(3, on: Fixture.second)), "Vendor integration")
            XCTAssertTrue(feed.selections.isEmpty)
        }

        try await withMonitor(layout: Fixture.layout(shared: true)) { monitor, feed in
            for number in [1, 2] {
                let ambiguous = self.key(number)
                XCTAssertEqual(monitor.session.canonical(ambiguous), ambiguous)
                XCTAssertFalse(monitor.canTest(ambiguous))
                monitor.test(ambiguous)
                XCTAssertNil(monitor.testKey)
            }
            self.edge("SA_1", true, at: 10, to: monitor)
            self.edge("SA_1", false, at: 20, to: monitor)
            XCTAssertEqual(monitor.session.completed, 0)
            XCTAssertEqual(monitor.rehearsal.state, .idle)
            self.layer(Fixture.second, at: 30, to: monitor)
            XCTAssertTrue(monitor.canTest(self.key(2, on: Fixture.second)))
            XCTAssertEqual(monitor.session.canonical(self.key(2, on: Fixture.second)), self.key(1, on: Fixture.second))
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    @MainActor
    func testWideCapWithOneUnavailableRouteCannotBeRehearsed() async throws {
        let keymap = String(decoding: Fixture.keymap(), as: UTF8.self)
            .replacingOccurrences(of: #"["SA_1","SA_2"]"#, with: #"["SA_1","KV_OAI_AG02"]"#)
        let layout = try InputLayout(keymap: Data(keymap.utf8), actions: Fixture.actions)
        try await withMonitor(layout: layout) { monitor, feed in
            XCTAssertEqual(monitor.session.canonical(self.key(2)), self.key(2))
            for number in [2, 1] {
                XCTAssertFalse(monitor.canTest(self.key(number)))
                monitor.test(self.key(number))
                XCTAssertNil(monitor.testKey)
            }
            self.edge("SA_1", true, at: 10, to: monitor)
            XCTAssertFalse(monitor.session.isDown(self.key(1)))
            self.edge("SA_1", false, at: 20, to: monitor)
            self.edge("KV_OAI_AG02", true, at: 30, to: monitor)
            XCTAssertFalse(monitor.session.isDown(self.key(2)))
            self.edge("KV_OAI_AG02", false, at: 40, to: monitor)
            XCTAssertEqual(monitor.session.rawEdges, 4)
            XCTAssertEqual(monitor.session.completed, 0)
            XCTAssertTrue(monitor.session.counts.isEmpty)
            XCTAssertNil(monitor.session.lastKey)
            XCTAssertFalse(monitor.session.history.contains { $0.kind == .down || $0.kind == .up })
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    @MainActor
    func testSavingASplitCapCancelsRehearsalAndRestoresIndependentKeys() async throws {
        try await withMonitor { monitor, feed in
            monitor.test(self.key(2))
            XCTAssertEqual(monitor.testKey, self.key(1))
            self.edge("SA_1", true, at: 10, to: monitor)
            self.edge("SA_1", false, at: 20, to: monitor)

            let saved = await monitor.savePreferences(PadPreferences(), revision: monitor.settingsRevision)
            XCTAssertTrue(saved)
            XCTAssertTrue(monitor.preferences.wideCaps.isEmpty)
            XCTAssertNil(monitor.testKey)
            XCTAssertEqual(monitor.rehearsal.cancelled, 1)
            XCTAssertEqual(monitor.session.canonical(self.key(2)), self.key(2))

            monitor.test(self.key(1))
            self.edge("SA_2", true, at: 30, to: monitor)
            self.edge("SA_2", false, at: 40, to: monitor)
            XCTAssertEqual(monitor.rehearsal.state, .idle)
            self.edge("SA_1", true, at: 50, to: monitor)
            self.edge("SA_1", false, at: 350, to: monitor)
            XCTAssertEqual(monitor.rehearsal.holds, 1)
            XCTAssertEqual(monitor.session.counts, [self.key(1): 1, self.key(2): 1])
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    @MainActor
    func testEachExitClearsPendingRehearsal() async throws {
        for exit in Exit.allCases {
            try await withMonitor { monitor, feed in
                monitor.test(self.key(1))
                self.edge("SA_1", true, at: 10, to: monitor)
                self.edge("SA_1", false, at: 20, to: monitor)
                XCTAssertEqual(monitor.rehearsal.state, .waitingForSecondTap, "\(exit)")

                switch exit {
                case .disconnect: monitor.receive(.link(.waiting))
                case .layer: self.layer(Fixture.second, at: 25, to: monitor)
                case .edit: monitor.setEditing(true)
                case .browse: monitor.setBrowsing(true)
                case .stop: monitor.stop()
                case .clear: monitor.resetCounts()
                }

                XCTAssertNil(monitor.testKey, "\(exit)")
                XCTAssertNil(monitor.rehearsal.deadline, "\(exit)")
                XCTAssertEqual(monitor.rehearsal.state, .idle, "\(exit)")
                XCTAssertEqual(monitor.rehearsal.cancelled, exit == .clear ? 0 : 1, "\(exit)")
                XCTAssertEqual(monitor.session.completed, exit == .clear ? 0 : 1, "\(exit)")
                self.edge("SA_1", true, at: 350, to: monitor)
                self.edge("SA_1", false, at: 400, to: monitor)
                XCTAssertEqual(monitor.rehearsal.taps, 0, "\(exit)")
                XCTAssertEqual(monitor.rehearsal.doubleTaps, 0, "\(exit)")
                XCTAssertEqual(monitor.rehearsal.holds, 0, "\(exit)")
                XCTAssertTrue(feed.selections.isEmpty, "\(exit)")
            }
        }
    }

    @MainActor
    func testChangingLayersCancelsJoinedHoldAndKeepsCountsSeparate() async throws {
        try await withMonitor { monitor, feed in
            monitor.test(self.key(2))
            self.edge("SA_1", true, at: 1, to: monitor)
            self.edge("SA_1", false, at: 5, to: monitor)
            self.edge("SA_1", true, at: 310, to: monitor)
            self.edge("SA_2", true, at: 311, to: monitor)
            self.layer(Fixture.second, at: 320, to: monitor)
            XCTAssertEqual(monitor.session.cancelled, 1)
            XCTAssertEqual(monitor.rehearsal.cancelled, 1)
            XCTAssertEqual(monitor.rehearsal.taps, 1)
            XCTAssertNil(monitor.testKey)
            self.edge("SA_1", false, at: 330, stillHeld: true, to: monitor)
            self.edge("SA_2", false, at: 331, to: monitor)

            let first = self.key(1, on: Fixture.second)
            let second = self.key(2, on: Fixture.second)
            XCTAssertEqual(monitor.session.canonical(second), first)
            monitor.test(second)
            XCTAssertEqual(monitor.testKey, first)
            self.edge("SA_1", true, at: 340, to: monitor)
            self.edge("SA_2", true, at: 350, to: monitor)
            self.edge("SA_1", false, at: 360, stillHeld: true, to: monitor)
            self.edge("SA_2", false, at: 650, to: monitor)
            XCTAssertEqual(monitor.rehearsal.holds, 1)
            XCTAssertEqual(monitor.rehearsal.taps, 0)
            XCTAssertEqual(monitor.session.counts, [self.key(1): 1, first: 1])
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    @MainActor
    func testTimerFirstRespectsTheTimestampOfTheLastJoinedRelease() async throws {
        for release in [299, 300] {
            let clock = ManualContactClock()
            try await withMonitor(timer: clock.timer) { monitor, feed in
                monitor.test(self.key(2))
                self.edge("SA_2", true, at: 0, to: monitor)
                self.edge("SA_1", true, at: 10, to: monitor)
                self.edge("SA_2", false, at: 20, stillHeld: true, to: monitor)
                XCTAssertEqual(clock.deadlines, [300])
                clock.advance(to: 299)
                XCTAssertEqual(monitor.rehearsal.state, .pressed)
                clock.advance(to: 300)
                XCTAssertEqual(monitor.rehearsal.state, .held)
                XCTAssertEqual(monitor.rehearsal.holds, 1)
                XCTAssertEqual(monitor.session.completed, 0)

                self.edge("SA_1", false, at: release, to: monitor)
                XCTAssertEqual(monitor.session.completed, 1)
                XCTAssertEqual(monitor.rehearsal.state, release == 299 ? .waitingForSecondTap : .idle)
                XCTAssertEqual(monitor.rehearsal.holds, release == 299 ? 0 : 1)
                clock.advance(to: 549)
                XCTAssertEqual(monitor.rehearsal.taps, release == 299 ? 1 : 0)
                XCTAssertEqual(monitor.rehearsal.state, .idle)
                XCTAssertTrue(feed.selections.isEmpty)
            }
        }
    }

    @MainActor
    func testCancelledTimerCannotAdvanceANewRehearsalOfTheSameKey() async throws {
        let clock = ManualContactClock()
        try await withMonitor(timer: clock.timer) { monitor, feed in
            monitor.test(self.key(1))
            self.edge("SA_1", true, at: 0, to: monitor)
            monitor.stopTesting()
            self.edge("SA_1", false, at: 1, to: monitor)
            XCTAssertEqual(monitor.rehearsal.cancelled, 1)
            XCTAssertEqual(clock.cancelled, [300])

            monitor.test(self.key(2))
            XCTAssertEqual(monitor.testKey, self.key(1))
            self.edge("SA_2", true, at: 10, to: monitor)
            self.edge("SA_2", false, at: 50, to: monitor)
            // Both callbacks have the same key and deadline. Deliver the cancelled one first.
            XCTAssertEqual(clock.deadlines, [300, 310, 300])
            try clock.deliverCancelled(at: 300)
            XCTAssertEqual(monitor.rehearsal.state, .waitingForSecondTap)
            XCTAssertEqual(monitor.rehearsal.taps, 0)
            clock.advance(to: 300)
            XCTAssertEqual(monitor.rehearsal.taps, 1)
            XCTAssertEqual(monitor.rehearsal.holds, 0)
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    @MainActor
    func testProductionTimerCancelsAlreadyDueWorkBeforeItRuns() async {
        let timer = ContactTimer()
        let fired = XCTestExpectation(description: "Replacement timer ran")
        timer.schedule(at: 0) { XCTFail("Cancelled timer fired") }
        timer.cancel()
        let now = Int(ProcessInfo.processInfo.systemUptime * 1_000)
        timer.schedule(at: now + 1) { fired.fulfill() }
        let result = await XCTWaiter.fulfillment(of: [fired], timeout: 2)
        XCTAssertEqual(result, .completed)
    }

    private enum Exit: CaseIterable {
        case disconnect, layer, edit, browse, stop, clear
    }

    private func key(_ number: Int, on position: LayerPosition = Fixture.first) -> PhysicalKey {
        PhysicalKey(position: position, number: number)
    }

    @MainActor
    private func layer(_ position: LayerPosition, at milliseconds: Int, to monitor: PadMonitor) {
        monitor.receive(.activity(1, .layer(position), milliseconds, .ready, false))
    }

    @MainActor
    private func edge(_ route: String, _ down: Bool, at milliseconds: Int, stillHeld: Bool? = nil,
                      to monitor: PadMonitor) {
        monitor.receive(.activity(1, .edge(route: route, down: down), milliseconds, .ready, stillHeld ?? down))
    }

    @MainActor
    private func withMonitor(layout saved: InputLayout? = nil, timer: ContactTimer? = nil,
                             _ test: @MainActor (PadMonitor, RecordingRehearsalFeed) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("beckon-rehearsal-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
        let layout = try saved ?? Fixture.layout()
        var preferences = PadPreferences()
        preferences.setWide(try XCTUnwrap(KeyPair(1, 2)), enabled: true)
        _ = try store.save(preferences, replacing: store.load())

        let feed = RecordingRehearsalFeed()
        let monitor = PadMonitor(store: store, useTimers: timer != nil, timer: timer) { _ in feed }
        monitor.start()
        defer { monitor.stop() }
        await monitor.loadPreferences()
        monitor.receive(.connected(1, .usb, .success(layout)))
        layer(Fixture.first, at: 0, to: monitor)
        try await test(monitor, feed)
    }
}

private final class RecordingRehearsalFeed: PadFeed {
    private(set) var selections: [LayerSelection] = []

    func select(_ request: LayerSelection) {
        selections.append(request)
    }
}
